// SC 880 6.40E, Mac OS 9.0.4, EPSON Printer Server (ATPEndpoint at 0xf394).
// See docs/reverse-engineering/05-printers.md §4.7 for fork hashes and captures.
import AppleTalkCore
import Foundation

extension ClassicPrinterType {
    /// EPSON Stylus COLOR 880 that EPSON Printer Server shares on Mac OS 9. The NBP type was seen on the network (§4.7).
    public static let epsonShared = ClassicPrinterType(
        token: "sc880",
        displayName: "Shared EPSON SC 880",
        nbpType: "EPSON Stylus COLOR 880",
        kind: .inkjet, transport: "epsonATP", needsName: true,
        jobFormat: .printFile(.epsonShared)
    )
}

extension StyleWriterPrintFile.Model {
    /// Intermediate PICTs for SC 880 6.40E. PREC 44 gives the printable rectangle and PREC 50 the sheet in dots (§4.7).
    public static let epsonShared = Self(
        name: "EPSON SC 880",
        pageWidth: 594, pageHeight: 743, // 2,970 by 3,715 dots at 360 dpi
        paper: [-9, -9, 783, 603], paperDots: [-45, -45, 3915, 3015],
        mark: .init(offset: 116, bytes: Array("6Mz ".utf8)), // The driver's signature at the end of PREC 44
        printRecord: { _ in EpsonSpool.printRecord() }
    )
}

/// EPSON Printer Server pulls QuickDraw files over ATP (Inside AppleTalk, 2nd ed., ch. 9).
/// The network card driver uses a different NBP type and PAP.
struct EpsonSharedPrinterDriver: PrinterDriver {
    /// How long the Mac may take to ask for the last block again. Tests shorten it.
    var lastReleaseWait: Duration = .seconds(10)

    let printers = [ClassicPrinterType.epsonShared]

    /// Use the same intermediate PICT pages as Printer Share. The SC 880 wrapper needs
    /// the resolved share name, which is available only at submission time (§4.7).
    func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data {
        try await StyleWriterPrinterDriver.makePrintFile(from: file, for: printer, color: color)
    }

    /// Command 0 requests the host's 54-byte information record after a four-byte result (§4.7).
    func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus {
        var ids = ATPTransactionIDGenerator()
        return try await query(printer, link, transactionID: ids.next())
    }

    /// A status check and a submission must use distinct XO IDs (Inside AppleTalk, p. 9-6).
    private func query(_ printer: AppleTalkAddress, _ link: PrinterLink, transactionID: UInt16) async throws -> PrinterStatus {
        var request = try command(0, size: 108, link: link)
        request[73] = 54
        let reply = try await ask(request, printer, link, transactionID: transactionID)
        guard reply.count == 58, reply.prefix(4).allSatisfy({ $0 == 0 }) else { throw Failure.rejected }
        return PrinterStatus(text: "Shared by EPSON Printer Server")
    }

    /// The NBP object occupies a Str32 slot at offset 2 in both requests (§4.7).
    private func command(_ opcode: UInt8, size: Int, link: PrinterLink) throws -> Data {
        guard let object = link.object, !object.isEmpty else { throw Failure.nameRequired }
        var request = Data([opcode, 1]) + object.pascalField(34)
        request.append(Data(count: size - request.count))
        return request
    }

    /// ATP XO with all response slots available (Inside AppleTalk, pp. 9-5–9-10).
    private func ask(_ data: Data, _ printer: AppleTalkAddress, _ link: PrinterLink, transactionID: UInt16) async throws -> Data {
        let request = ATPPacketBuilder.requestPacket(
            transactionID: transactionID, userBytes: 0, payload: data
        )
        let reply = try await link.io.atpRequest(request, to: printer, from: link.localAddress.socket, timeout: .seconds(5))
        return Data(reply.payload)
    }

    /// SC 880 submission failures before or during the two fork transfers (§4.7).
    enum Failure: Error, CustomStringConvertible {
        case nameRequired, rejected, invalidJob, transferInterrupted

        var description: String {
            switch self {
            case .nameRequired: return "The SC 880 needs the printer's AppleTalk share name."
            case .rejected: return "EPSON Printer Server rejected the request. Check the share name and password settings."
            case .invalidJob: return "The SC 880 needs a QuickDraw job of 1 to 128 pages."
            case .transferInterrupted: return "EPSON Printer Server stopped responding. Check the Mac's queue before retrying."
            }
        }
    }

    /// SC 880 command 1 supplies the Finder type and both fork lengths. The host assigns
    /// a two-byte transfer ID and starts making requests from a second socket (§4.7).
    func send(
        _ job: Data, to printer: AppleTalkAddress, over link: PrinterLink,
        status: (@Sendable (String) -> Void)?, progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {
        guard let object = link.object else { throw Failure.nameRequired }
        let spool = try EpsonSpool(job: job, object: object)
        var ids = ATPTransactionIDGenerator()
        _ = try await query(printer, link, transactionID: ids.next())
        var request = try command(1, size: 212, link: link)
        // §4.7 command 1: Finder creator/type, fork lengths at 86/90, then
        // creation and modification dates in seconds since the 1904 Mac epoch.
        request[73] = 1
        request.replaceSubrange(74..<82, with: "J5MTPFIL".utf8)
        request.put32(spool.data.count, at: 86)
        request.put32(spool.resources.count, at: 90)
        let now = Int(truncatingIfNeeded: Int64(Date().timeIntervalSince1970) + 2_082_844_800)
        request.put32(now, at: 94)
        request.put32(now, at: 98)
        request[142] = 255
        request[143] = 255
        let name = "SpoolFile\(UInt32.random(in: 1 ... .max))"
        request.replaceSubrange(148..<212, with: name.pascalField(64))
        let reply = try await ask(request, printer, link, transactionID: ids.next())
        guard reply.count == 4, reply.suffix(2) == Data([0, 0]) else { throw Failure.rejected }
        let released = try await transfer(
            spool, id: Data(reply.prefix(2)), printer: printer, link: link, progress: progress
        )
        guard !released else { return }
        // ATP sends the release once (ch. 9, p. 9-7), and after the last block no new request shows that it
        // arrived. A Mac that is still there would have asked again for what it missed, so if it answers now,
        // it has the whole job. If it doesn't, the connection broke and the job may be incomplete.
        do {
            _ = try await query(printer, link, transactionID: ids.next())
        } catch let error as CancellationError {
            throw error
        } catch {
            throw Failure.transferInterrupted
        }
    }

    /// One outstanding host pull at a time. Retain each response until release, and
    /// honour selective retransmission (Inside AppleTalk, pp. 9-6–9-10).
    /// Returns false if the last block was sent but its release never came.
    private func transfer(
        _ spool: EpsonSpool, id: Data, printer: AppleTalkAddress, link: PrinterLink,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> Bool {
        var peer: AppleTalkAddress?
        var lastID: UInt16?
        var pending: AppleTalkDatagram?
        var completed = 0
        let total = spool.data.count + spool.resources.count
        var released = false
        for fork in [spool.data, spool.resources] {
            // §4.7: 4,616 file bytes, plus transfer ID and fork flags, per response.
            for start in stride(from: 0, to: fork.count, by: 4616) {
                let end = min(fork.count, start + 4616)
                let payload = id + Data([end == fork.count ? 4 : 0, 0]) + fork[start..<end]
                var transaction: UInt16?
                let isLast = completed + end - start == total
                var deadline = ContinuousClock.now + .seconds(30)
                while true {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else {
                        if isLast, transaction != nil { break }
                        throw Failure.transferInterrupted
                    }
                    let packet: AppleTalkDatagram
                    if let next = pending {
                        packet = next
                        pending = nil
                    } else if let next = try await link.io.nextDatagram(before: deadline) {
                        packet = next
                    } else {
                        try await Task.sleep(for: .milliseconds(2))
                        continue
                    }
                    guard packet.protocolType == DDPConstants.protocolATP,
                          packet.destinationSocket == link.localAddress.socket,
                          packet.sourceNode == printer.node,
                          packet.sourceNet == printer.network || packet.sourceNet == 0 || printer.network == 0,
                          let header = ATPHeader(data: packet.payload) else { continue }
                    let sender = AppleTalkAddress(network: printer.network, node: printer.node, socket: packet.sourceSocket)
                    guard peer == nil || peer == sender else { continue }
                    if header.isRelease, transaction == header.transactionID {
                        released = isLast
                        break
                    }
                    guard header.isRequest, header.isExactlyOnce, header.payload == Data(count: 4),
                          header.bitmapOrSeq != 0, header.transactionID != lastID else { continue }
                    // The Mac issues pulls serially (§4.7). A new request can beat
                    // the prior TRel, which ATP sends only once (ch. 9, p. 9-7).
                    if let transaction, transaction != header.transactionID {
                        pending = packet
                        break
                    }
                    peer = sender
                    transaction = header.transactionID
                    let packets = ATPPacketBuilder.responsePackets(
                        transactionID: header.transactionID, userBytes: 0, payload: payload
                    )
                    for (sequence, response) in packets.enumerated() where header.bitmapOrSeq & (1 << sequence) != 0 {
                        try await link.io.sendDDP(
                            destination: sender, sourceSocket: link.localAddress.socket,
                            protocolType: DDPConstants.protocolATP, payload: response
                        )
                    }
                    if isLast { deadline = .now + lastReleaseWait }
                }
                lastID = transaction
                completed += end - start
                progress?(completed, total)
            }
        }
        return released
    }
}
