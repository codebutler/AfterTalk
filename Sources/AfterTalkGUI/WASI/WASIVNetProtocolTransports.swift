// WASIVNetProtocolTransports.swift
// AfterTalkGUI
//
// Browser/WebAssembly virtual TCP/IP (`10.0.2.1/24` + Wisp v1/v2) protocol transport
// adapters and servers wiring all remaining TCP/UDP clients and daemons onto
// `WASIVNetBridge` (`WASIVNetTCPConnection`, `WASIVNetTCPListener`, `WASIVNetUDPSocket`):
//
// 1. `WASITimbuktuTCPTransportProvider` & `WASITimbuktuTCPStream` (UDP 407/1419 + TCP)
// 2. `WASIANAUDPTransport` (NetCommander UDP 3283)
// 3. `WASIEPPCByteStream` (Mac OS 9 `eppc://` TCP 3031 for `EPPCClient`)
// 4. `WASILPRServer` (RFC 1179 Line Printer Daemon TCP 515 over `LPRSessionStateMachine`)
// 5. `WASIAURPUDPWireLink` (RFC 1504 AURP UDP 387 for `AURPTunnelService` & `AURPRouterPort`)
//
// All `#if os(WASI)` code remains strictly isolated inside `Sources/AfterTalkGUI/WASI/`.

#if os(WASI)

import Foundation
import AppleNetworkAssistant
import AppleTalkCore
import PAPProtocol
import PPCToolbox
import TimbuktuProtocol
import Utilities

// MARK: - 1. Timbuktu Pro over Virtual TCP/IP (UDP 407/1419 + Raw TCP Stream)

/// Raw unframed byte stream backed by ``WASIVNetTCPConnection`` for Timbuktu Pro over TCP/IP.
///
/// Verified in `pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x1000eb7c, 0x1000f4e4`
/// (`docs/reverse-engineering/11-timbuktu.md` §2): Timbuktu TCP service streams carry zero
/// transport-level framing headers.
final class WASITimbuktuTCPStream: TimbuktuStreamTransport, @unchecked Sendable {
    private let connection: WASIVNetTCPConnection
    private var leftover = Data()
    private var closed = false

    /// Wraps an already-connected virtual TCP stream.
    init(connection: WASIVNetTCPConnection) {
        self.connection = connection
    }

    /// Writes raw unframed bytes to the remote Timbuktu service stream.
    func send(_ data: Data) async throws {
        guard !closed else { throw TimbuktuError.sessionClosed }
        guard !data.isEmpty else { return }
        try connection.write(data)
    }

    /// Reads up to `maxBytes` from the remote Timbuktu stream, preserving excess bytes for the
    /// next call, or returns `nil` on clean EOF.
    func receive(maxBytes: Int) async throws -> Data? {
        guard maxBytes > 0 else { return Data() }
        if !leftover.isEmpty {
            let n = min(maxBytes, leftover.count)
            let chunk = Data(leftover.prefix(n))
            leftover.discardFirst(n)
            return chunk
        }
        guard !closed else { return nil }
        guard let incoming = await connection.read() else {
            return nil
        }
        if incoming.count <= maxBytes {
            return incoming
        }
        let head = Data(incoming.prefix(maxBytes))
        leftover.append(incoming.dropFirst(maxBytes))
        return head
    }

    /// Closes the underlying virtual TCP connection and clears buffered leftover bytes.
    func close() async {
        guard !closed else { return }
        closed = true
        leftover.removeAll()
        connection.close()
    }
}

/// WASI virtual-network ``TimbuktuTransportProvider`` connecting to Timbuktu Pro TCP/IP hosts
/// on `10.0.2.0/24` guests or public hosts over Wisp v1/v2.
///
/// Matches native ``TimbuktuTCPIPTransportProvider`` (`pef_0_Host.TCPIPOTTransport.ppc.pef`
/// `docs/reverse-engineering/11-timbuktu.md` §2):
/// - `0x0023` / `0x0020` Info Query and Session Setup transactions execute over raw UDP port `407`
///   (default) or `1419` with zero extra framing header and automatic retransmission.
/// - Control / Observe / Send service streams connect over raw TCP to the dynamic port returned
///   in the `0x0023 / 0x07` or `0x0020 / 0x00` reply.
final class WASITimbuktuTCPTransportProvider: TimbuktuTransportProvider, @unchecked Sendable {
    let host: String
    let udpPort: UInt16

    var endpointDescription: String {
        "\(host):\(udpPort)"
    }

    init(host: String, udpPort: UInt16 = TimbuktuConstants.defaultUDPPort) {
        self.host = host
        self.udpPort = udpPort
    }

    /// Executes one unframed Timbuktu UDP transaction (`0x0023` / `0x0020`) with up to 3 retries
    /// across `timeout` (`pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x100020b0`).
    func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        try WASINetworkAddressGuard.validate(host)
        let sock = try WASIVNetUDPSocket.open(port: 0)
        defer { sock.close() }

        let targetHost = host
        let targetPort = udpPort
        let desc = endpointDescription
        let attempts = 3
        let perAttempt = max(Duration.milliseconds(250), timeout / attempts)

        let reply: Data? = try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask {
                for await dg in sock.incoming {
                    if !dg.data.isEmpty {
                        return dg.data
                    }
                }
                return nil
            }
            group.addTask {
                let deadline = ContinuousClock.now.advanced(by: timeout)
                for attempt in 0..<attempts {
                    try Task.checkCancellation()
                    guard sock.send(to: targetHost, port: targetPort, data: payload) else {
                        throw TimbuktuError.unsupportedTransport("Failed to transmit UDP transaction to \(desc)")
                    }
                    let remaining = deadline - ContinuousClock.now
                    guard remaining > .zero else { break }
                    let wait = min(perAttempt, remaining)
                    if attempt < attempts - 1 {
                        try await Task.sleep(for: wait)
                    } else {
                        try await Task.sleep(for: remaining)
                    }
                }
                sock.close()
                return nil
            }

            while let result = try await group.next() {
                if let data = result, !data.isEmpty {
                    group.cancelAll()
                    return data
                }
            }
            return nil
        }

        if let reply, !reply.isEmpty {
            return reply
        }
        throw TimbuktuError.timeout("UDP transaction to \(endpointDescription)")
    }

    /// Opens a raw unframed virtual TCP stream to the dynamic Timbuktu service `port`.
    func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        try WASINetworkAddressGuard.validate(host)
        let conn = try await WASIVNetTCPConnection.connect(host: host, port: port, timeout: timeout)
        return WASITimbuktuTCPStream(connection: conn)
    }
}

// MARK: - 2. Apple Network Assistant / ARD 1.x over Virtual UDP (Port 3283)

/// WASI virtual-network ``ANADatagramTransport`` carrying 4-byte-header `NetCommander` packets
/// over ``WASIVNetUDPSocket`` (IPv4 UDP port `3283`, max `1450` B payload).
///
/// Verified against `Remote Desktop Startup` (`PROC 600` `FUN_10004a6c @ 0x10004a6c`) and
/// `ARD Agent` (`FUN_00006374 @ 0x00006374`, `docs/reverse-engineering/01-ana-ard.md` §2.3):
/// - Classic Mac `PROC 600` transmits UDP replies back to static port `3283` (`0x0CD3`), so this
///   transport prefers binding virtual UDP port `3283` on `10.0.2.1` when targeting port `3283`,
///   falling back to an ephemeral port if unavailable.
/// - Reports `10.0.2.1:<boundPort>` as `localNetAddress` so `0x23 sub=1` `observerAddress`
///   routes `0x03` framebuffer datagrams cleanly back to `VirtualTCPIPRouter`.
final class WASIANAUDPTransport: ANADatagramTransport, @unchecked Sendable {
    let transportKind: ANATransportKind = .udpIPv4
    let maxPayloadSize: Int = ANAConstants.maxUDPPayloadSize
    let localNetAddress: ANANetAddress

    private let remoteHost: String
    private let remoteIPv4: UInt32?
    private let remotePort: UInt16
    private let socket: WASIVNetUDPSocket
    private var iterator: AsyncStream<WASIVNetUDPDatagram>.AsyncIterator?
    private var isClosed = false

    /// Virtual LAN gateway address `10.0.2.1` in host byte order.
    private static let gatewayIPv4HostOrder: UInt32 = 0x0A00_0201

    /// Opens a virtual UDP socket bound on `10.0.2.1` for communicating with `remoteHost:remotePort`.
    init(remoteHost: String, remotePort: UInt16 = ANAConstants.udpPort) throws {
        try WASINetworkAddressGuard.validate(remoteHost)
        self.remoteHost = remoteHost
        self.remoteIPv4 = ANANetAddress.parseIPv4(remoteHost)
        self.remotePort = remotePort

        // Prefer static UDP 3283 when targeting standard ANA/ARD port 3283 (PROC 600 FUN_10004a6c).
        let preferredBind: UInt16 = (remotePort == ANAConstants.udpPort) ? ANAConstants.udpPort : 0
        let opened: WASIVNetUDPSocket
        if preferredBind != 0, let staticSock = try? WASIVNetUDPSocket.open(port: preferredBind) {
            opened = staticSock
        } else {
            opened = try WASIVNetUDPSocket.open(port: 0)
        }
        self.socket = opened
        let effectivePort = opened.port != 0 ? opened.port : ANAConstants.udpPort
        self.localNetAddress = .ipv4(address: Self.gatewayIPv4HostOrder, port: effectivePort)
    }

    /// Encodes and transmits one `NetCommander` datagram to `remoteHost:remotePort`.
    func send(_ datagram: ANADatagram) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let wire = try ANAWireCodec.encodeDatagram(datagram, maxPayloadSize: maxPayloadSize)
        guard socket.send(to: remoteHost, port: remotePort, data: wire) else {
            throw ANAClientError.transportError("Virtual UDP send failed to \(remoteHost):\(remotePort)")
        }
    }

    /// Receives the next valid `NetCommander` datagram from `remoteHost:remotePort`, or `nil` on close.
    func receive() async throws -> ANADatagram? {
        if iterator == nil {
            iterator = socket.incoming.makeAsyncIterator()
        }
        while !isClosed && !Task.isCancelled {
            guard let dg = await iterator?.next() else {
                return nil
            }
            // Filter by source port when non-zero, and by source IP when targeting a literal unicast IPv4.
            if dg.sourcePort != 0 && dg.sourcePort != remotePort {
                continue
            }
            if let expectedIP = remoteIPv4,
               expectedIP != 0xFFFF_FFFF,
               let srcIP = ANANetAddress.parseIPv4(dg.sourceHost),
               srcIP != expectedIP {
                continue
            }
            if let decoded = try? ANAWireCodec.decodeDatagram(dg.data) {
                return decoded
            }
        }
        return nil
    }

    /// Closes the virtual UDP socket and ends any pending receive call.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        socket.close()
    }
}

// MARK: - 3. Program Linking `eppc://` Virtual TCP Byte Stream (TCP 3031)

/// ``EPPCByteStream`` backed by ``WASIVNetTCPConnection`` so ``EPPCClient`` executes its full
/// Mac OS 9.2.2 `'PPCT'` v0 handshake, COBS-ZPE 20-byte-trailer framing, PBKDF2-DES auth,
/// chained 16-byte-inner HMAC-SHA1 verification, `'LPRT'`/`'LRSP'` listing, and AppleEvent
/// send/reply directly over `VirtualTCPIPRouter` (`10.0.2.0/24` guests or Wisp TCP).
final class WASIEPPCByteStream: EPPCByteStream, @unchecked Sendable {
    private let connection: WASIVNetTCPConnection

    private init(connection: WASIVNetTCPConnection) {
        self.connection = connection
    }

    /// Opens an outbound virtual TCP connection to `host:port` (default TCP 3031).
    static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort,
        timeout: Duration = .seconds(5)
    ) async throws -> WASIEPPCByteStream {
        let conn = try await WASIVNetTCPConnection.connect(host: host, port: port, timeout: timeout)
        return WASIEPPCByteStream(connection: conn)
    }

    func write(_ data: Data) async throws {
        try connection.write(data)
    }

    func read() async throws -> Data? {
        await connection.read()
    }

    func close() async {
        connection.close()
    }
}

/// What an LPR connection waits for: data, its end, or silence after a data file that came up short (RFC 1179, Section 6.3).
private enum LPRConnectionEvent: Sendable {
    case data(Data)
    /// Nothing came for a while after the piece of data with this number.
    case idle(since: Int)
    case closed
}

// MARK: - 4. RFC 1179 LPR Virtual TCP Print Server (TCP 515)

/// Browser/WASI RFC 1179 Line Printer Daemon (LPD / LPR) listening on `10.0.2.1:<port>`
/// (default TCP port `515`, RFC 1179 §3.1) via ``WASIVNetTCPListener``.
///
/// Reuses ``LPRSessionStateMachine`` (`Sources/PAPProtocol/LPRProtocol.swift`) verbatim for
/// RFC 1179 §5–§7 command/subcommand/control-file parsing, Apple LaserWriter 8.5.1+ `0`-length
/// streaming and Classic Mac OS 8.1 fixed-length shortfall idle recovery (`PCFSharedLib68K.pef`).
actor WASILPRServer {
    let printerName: String
    let port: UInt16
    let shortfallIdleTimeout: Duration
    private let onJobReceived: @Sendable (LPRReceivedJob) async -> Void

    private var listener: WASIVNetTCPListener?
    private var acceptTask: Task<Void, Never>?
    private var activeConnectionTasks: [Int32: Task<Void, Never>] = [:]
    private(set) var isRunning = false
    private(set) var completedJobCount = 0

    init(
        printerName: String,
        port: UInt16 = LPRConstants.defaultPort,
        shortfallIdleTimeout: Duration = .seconds(LPRConstants.defaultShortfallIdleTimeoutSeconds),
        onJobReceived: @escaping @Sendable (LPRReceivedJob) async -> Void
    ) {
        self.printerName = printerName
        self.port = port
        self.shortfallIdleTimeout = shortfallIdleTimeout
        self.onJobReceived = onJobReceived
    }

    /// Starts listening on virtual TCP port `port` (`10.0.2.1:<port>`).
    func start() throws -> UInt16 {
        guard !isRunning else { return port }
        let tcpListener = try WASIVNetTCPListener.listen(port: port)
        self.listener = tcpListener
        self.isRunning = true

        acceptTask = Task { [weak self] in
            for await conn in tcpListener.incoming {
                await self?.spawnConnection(conn)
            }
        }
        return port
    }

    /// Stops listening and terminates all active LPR client sessions cleanly.
    func stop() {
        guard isRunning || listener != nil else { return }
        isRunning = false
        acceptTask?.cancel()
        acceptTask = nil
        listener?.close()
        listener = nil
        for task in activeConnectionTasks.values {
            task.cancel()
        }
        activeConnectionTasks.removeAll()
    }

    /// Formats an RFC 1179 §5.3 (short) or §5.4 (long) plain-text queue status report.
    func formatQueueStatus(queue: String, long: Bool) -> String {
        let activeJobs = max(0, activeConnectionTasks.count - 1)
        return LPRSessionStateMachine.formatQueueStatus(
            printerName: printerName,
            queue: queue,
            long: long,
            activeJobCount: activeJobs
        )
    }

    /// Wraps a raw plain-text LPR job (non-PostScript, non-PDF) into a minimal single/multi-page
    /// PostScript Level 1 document so Ghostscript WASM converts plain-text `lpr` jobs to PDF too.
    nonisolated static func wrapPlainTextAsPostScript(_ data: Data, title: String) -> Data {
        let text = String(data: data, encoding: .utf8)
            ?? MacRomanCodec.decode(data)
            ?? String(decoding: data, as: UTF8.self)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        func psEscape(_ s: String) -> String {
            var out = ""
            out.reserveCapacity(s.count)
            for scalar in s.unicodeScalars {
                switch scalar {
                case "\\": out += "\\\\"
                case "(": out += "\\("
                case ")": out += "\\)"
                default:
                    if scalar.value >= 0x20 && scalar.value < 0x7F {
                        out.unicodeScalars.append(scalar)
                    } else if scalar == "\t" {
                        out += "    "
                    } else {
                        out.append(" ")
                    }
                }
            }
            return out
        }

        var ps = "%!PS-Adobe-3.0\n"
        ps += "%%Title: \(title.replacingOccurrences(of: "\n", with: " "))\n"
        ps += "%%Creator: AfterTalk LPR Server\n"
        ps += "%%Pages: (atend)\n"
        ps += "%%EndComments\n"
        ps += "/Courier findfont 10 scalefont setfont\n"

        let linesPerPage = 60
        var pageNum = 0
        var lineIndex = 0
        let totalLines = max(1, lines.count)

        while lineIndex < totalLines {
            pageNum += 1
            ps += "%%Page: \(pageNum) \(pageNum)\n"
            var y = 740
            for _ in 0..<linesPerPage {
                if lineIndex >= lines.count { break }
                let escaped = psEscape(lines[lineIndex])
                ps += "54 \(y) moveto (\(escaped)) show\n"
                y -= 12
                lineIndex += 1
            }
            ps += "showpage\n"
            if lines.isEmpty { break }
        }
        ps += "%%Trailer\n%%Pages: \(pageNum)\n%%EOF\n"
        return Data(ps.utf8)
    }

    /// Returns `"pdf"` if `data` already begins with `%PDF-`, `"postscript"` if it looks like
    /// PostScript (`%!`), or wraps plain text as PostScript so Ghostscript WASM always yields PDF.
    nonisolated static func prepareBrowserPayload(for job: LPRReceivedJob) -> (payloadKind: String, payloadData: Data) {
        let prefix = job.data.prefix(64)
        let asciiHead = String(decoding: prefix, as: UTF8.self)
        if asciiHead.hasPrefix("%PDF-") {
            return ("pdf", job.data)
        }
        if asciiHead.hasPrefix("%!") || asciiHead.contains("%!PS") {
            return ("postscript", job.data)
        }
        // Check for optional leading PJL / Ctrl-D (0x04) before `%!PS` from LaserWriter drivers.
        if let firstNonCtrl = job.data.firstIndex(where: { $0 >= 0x20 }),
           String(decoding: job.data[firstNonCtrl...].prefix(8), as: UTF8.self).hasPrefix("%!") {
            return ("postscript", Data(job.data[firstNonCtrl...]))
        }
        return ("postscript", wrapPlainTextAsPostScript(job.data, title: job.title))
    }

    private func spawnConnection(_ conn: WASIVNetTCPConnection) {
        let connID = conn.id
        let task = Task { [weak self] in
            await self?.handleConnection(conn)
            await self?.removeConnectionTask(id: connID)
        }
        activeConnectionTasks[connID] = task
    }

    private func removeConnectionTask(id: Int32) {
        activeConnectionTasks.removeValue(forKey: id)
    }

    private func deliverJob(_ raw: LPRCompletedRawJob, peerAddress: String) async {
        completedJobCount += 1
        let job = LPRReceivedJob(
            queue: raw.queue,
            dataFileName: raw.dataFileName,
            data: raw.data,
            controlFile: raw.controlFile,
            metadata: PostScriptMetadata.parse(raw.data),
            peerAddress: peerAddress,
            receivedAt: Date()
        )
        await onJobReceived(job)
    }

    private func handleConnection(_ conn: WASIVNetTCPConnection) async {
        defer { conn.close() }
        let peerAddress = conn.remoteHost.isEmpty ? "10.0.2.x" : conn.remoteHost
        var stateMachine = LPRSessionStateMachine()
        let timeout = shortfallIdleTimeout

        /// Executes ordered RFC 1179 state-machine actions onto `conn`, returning `true` if closed.
        func execute(_ actions: [LPRSessionAction]) async -> Bool {
            var shouldClose = false
            for action in actions {
                switch action {
                case .sendAck:
                    try? conn.write(Data([LPRConstants.ackByte]))
                case .sendNak:
                    try? conn.write(Data([LPRConstants.nakByte]))
                case .sendQueueStatus(let queue, let long, _):
                    let text = formatQueueStatus(queue: queue, long: long)
                    try? conn.write(Data(text.utf8))
                    shouldClose = true
                case .emitJob(let rawJob):
                    await deliverJob(rawJob, peerAddress: peerAddress)
                case .closeConnection:
                    shouldClose = true
                }
            }
            return shouldClose
        }

        // One task reads for as long as the connection lives. Cancelling a read that waits would end the
        // connection's stream for good, and with it the control file that follows a short data file.
        let (events, arrivals) = AsyncStream.makeStream(of: LPRConnectionEvent.self)
        let reader = Task {
            while let data = await conn.read() { arrivals.yield(.data(data)) }
            arrivals.yield(.closed)
        }
        var idleTimer: Task<Void, Never>?
        /// Counts what arrived, so that a timer that fires late is ignored.
        var received = 0
        defer {
            reader.cancel()
            idleTimer?.cancel()
        }

        for await event in events {
            let actions: [LPRSessionAction]
            switch event {
            case .data(let chunk):
                received += 1
                idleTimer?.cancel()
                actions = stateMachine.feed(chunk)
            case .idle(let since):
                guard since == received else { continue }
                actions = stateMachine.finishShortfallOnIdle()
            case .closed:
                _ = await execute(stateMachine.finishEOF(isCutOff: conn.endedInError))
                return
            }
            if await execute(actions) || stateMachine.isClosed { return }
            if stateMachine.isAwaitingShortfallIdleConfirmation && timeout > .zero {
                let since = received
                idleTimer = Task {
                    try? await Task.sleep(for: timeout)
                    arrivals.yield(.idle(since: since))
                }
            }
        }
        // The service was stopped.
        _ = await execute(stateMachine.finishEOF(isCutOff: true))
    }
}

// MARK: - 5. RFC 1504 AURP over Virtual UDP (Port 387)

/// WASI virtual-network ``AURPWireLink`` backed by ``WASIVNetUDPSocket`` (UDP port `387`,
/// RFC 1504 §2.5), enabling `AURPTunnelService` and `AURPRouterPort` to peer with `10.0.2.0/24`
/// guests or public AURP routers (GlobalTalk / Apple Internet Router / jrouter) over Wisp UDP.
final class WASIAURPUDPWireLink: AURPWireLink, @unchecked Sendable {
    let peerHost: String
    let peerPort: UInt16
    let localPort: UInt16

    private var socket: WASIVNetUDPSocket?
    private var rxTask: Task<Void, Never>?
    private var activePeerHost: String
    private var activePeerPort: UInt16
    /// Whether a `listen` link has been introduced to its peer. AURP has no authentication, so
    /// only a valid `Open-Req` may do that, and later datagrams must come from the same sender.
    private var hasLearnedPeer = false
    private let isWildcardPassive: Bool

    /// Creates an AURP virtual UDP wire link targeting `peerHost:peerPort` from local UDP `localPort`.
    init(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort
    ) {
        let trimmed = peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        self.isWildcardPassive = trimmed.isEmpty || lower == "*" || lower == "0.0.0.0" || lower == "listen"
        self.peerHost = trimmed
        self.peerPort = peerPort
        self.localPort = localPort
        self.activePeerHost = self.isWildcardPassive ? "" : trimmed
        self.activePeerPort = peerPort
    }

    /// Opens virtual UDP `localPort` (default `387`, falling back to ephemeral port `0` if busy)
    /// and returns the RFC 1504 IPv4 Domain Identifiers for `10.0.2.1` and the remote peer.
    func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    ) {
        if !isWildcardPassive {
            try WASINetworkAddressGuard.validate(peerHost)
        }
        let opened: WASIVNetUDPSocket
        if let preferred = try? WASIVNetUDPSocket.open(port: localPort) {
            opened = preferred
        } else if localPort != 0 {
            opened = try WASIVNetUDPSocket.open(port: 0)
        } else {
            throw AURPError.socketFailed(operation: "open(\(localPort))", errno: -1)
        }
        self.socket = opened

        let localDI: AURPDomainIdentifier = .ipv4(10, 0, 2, 1)
        let peerDI: AURPDomainIdentifier
        if isWildcardPassive {
            peerDI = .null
        } else if let literalDI = AURPDomainIdentifier(ipv4String: peerHost) {
            peerDI = literalDI
        } else {
            peerDI = .null
        }

        let expectedLiteralIP = isWildcardPassive ? nil : ANANetAddress.parseIPv4(peerHost)
        let passive = isWildcardPassive
        rxTask = Task { [weak self] in
            for await dg in opened.incoming {
                guard let self else { break }
                if passive {
                    if self.hasLearnedPeer {
                        guard dg.sourceHost == self.activePeerHost,
                              dg.sourcePort == self.activePeerPort else { continue }
                    } else {
                        guard !dg.sourceHost.isEmpty, dg.sourcePort != 0,
                              let packet = AURPPacket.decode(dg.data),
                              AURPPeerSession.isValidOpenRequest(packet) else { continue }
                        self.activePeerHost = dg.sourceHost
                        self.activePeerPort = dg.sourcePort
                        self.hasLearnedPeer = true
                    }
                    onPacket(dg.data)
                } else if let expected = expectedLiteralIP,
                          let src = ANANetAddress.parseIPv4(dg.sourceHost) {
                    if src == expected {
                        onPacket(dg.data)
                    }
                } else {
                    onPacket(dg.data)
                }
            }
        }

        return (localDI, peerDI)
    }

    /// Transmits one RFC 1504 AURP UDP datagram to the configured (or passively learned) peer.
    func send(_ data: Data) async throws {
        guard let socket else { throw AURPError.notOpen }
        guard !activePeerHost.isEmpty else { return }
        guard socket.send(to: activePeerHost, port: activePeerPort, data: data) else {
            throw AURPError.socketFailed(operation: "sendto(\(activePeerHost):\(activePeerPort))", errno: -1)
        }
    }

    /// Forgets the peer of a `listen` link, so that another router may introduce itself.
    func releaseLearnedPeer() async {
        guard isWildcardPassive else { return }
        hasLearnedPeer = false
        activePeerHost = ""
    }

    /// Closes the virtual UDP socket and stops the receive loop.
    func close() async {
        rxTask?.cancel()
        rxTask = nil
        socket?.close()
        socket = nil
    }
}

#endif // os(WASI)
