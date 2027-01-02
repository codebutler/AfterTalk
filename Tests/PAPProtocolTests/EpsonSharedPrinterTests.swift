import AppleTalkCore
import Foundation
import Testing
import ClassicMacFormats
@testable import PAPProtocol

@Suite struct EpsonSharedPrinterTests {
    @Test("SC 880 sharing and EPSONLQ2 cards dispatch to different drivers")
    func discovery() throws {
        let type = try #require(ClassicPrinterType.from(nbpType: "EPSON Stylus COLOR 880"))
        #expect(type == ClassicPrinterType.from(cliToken: "sc880"))
        #expect(type.transport == "epsonATP")
        #expect(type.virtual == nil)
        #expect(try PrinterDrivers.driver(for: type) is EpsonSharedPrinterDriver)
        #expect(try PrinterDrivers.driver(for: .epsonStylus) is RasterPAPPrinterDriver)
    }

    @Test("The SC 880 page table indexes rectangles and PICTs in both forks")
    func spool() throws {
        var file = StyleWriterPrintFile()
        try file.appendText("one\u{0C}two")
        let spool = try EpsonSpool(job: file.job(title: "report"), object: "Studio")
        let table = try #require(ResourceFork.getResource(from: spool.resources, type: "PREC", id: 41))
        #expect(table.count == 516)
        #expect(spool.data[120..<122] == Data([0, 2]))
        #expect(spool.data[122..<638] == table)
        var offset = 638
        for (page, picture) in file.pages.enumerated() {
            #expect(table.dropFirst(4 * page).prefix(4).reduce(0) { $0 * 256 + Int($1) } == offset)
            #expect(spool.data[offset..<(offset + 8)] == picture[2..<10])
            offset += 8
            #expect(spool.data[offset..<(offset + picture.count)] == picture)
            offset += picture.count
        }
        #expect(table.dropFirst(8).prefix(4).reduce(0) { $0 * 256 + Int($1) } == spool.data.count)
        let options = try #require(ResourceFork.getResource(from: spool.resources, type: "ESRC", id: 0))
        #expect(options.range(of: Data("Plain Paper".utf8)) != nil)
        let queue = try #require(ResourceFork.getResource(from: spool.resources, type: "PREC", id: 506))
        #expect(queue.prefix(7) == Data([6]) + Data("Studio".utf8))
    }

    @Test("Jobs exceeding the SC 880 offset table are rejected before submission")
    func pageLimit() throws {
        var file = StyleWriterPrintFile()
        try file.appendText(String(repeating: "page\u{0C}", count: 129))
        #expect(throws: EpsonSharedPrinterDriver.Failure.self) {
            try EpsonSpool(job: file.job(title: "long"), object: "Studio")
        }
    }
}

/// Regression for the two independent boundaries, ATP EOM and EPSON end of fork (§4.7).
private actor SC880Host: AppleTalkDatagramIO {
    static let server = AppleTalkAddress(network: 1, node: 9, socket: 244)
    private var incoming: [AppleTalkDatagram] = []
    private(set) var blocks: [Data] = []
    private var current = Data()
    private var retried = false
    private let ending: Ending

    /// What happens after the last block.
    enum Ending: CaseIterable { case released, releaseLost, disconnected }

    init(ending: Ending) { self.ending = ending }

    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {}
    func readDDP() async throws -> AppleTalkDatagram? {
        // Not an AsyncStream: a read that runs out of time would end the stream for good.
        incoming.isEmpty ? nil : incoming.removeFirst()
    }

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        let header = try #require(ATPHeader(data: payload))
        func reply(_ bytes: Data, socket: UInt8 = 243) {
            incoming.append(AppleTalkDatagram(
                sourceNet: 1, sourceNode: 9, sourceSocket: socket, destinationNet: 1, destinationNode: 2,
                destinationSocket: sourceSocket, protocolType: protocolType, payload: bytes
            ))
        }
        func pull(_ id: UInt16, bitmap: UInt8 = 255) {
            reply(ATPPacketBuilder.requestPacket(transactionID: id, userBytes: 0, payload: Data(count: 4), bitmap: bitmap))
        }
        if header.isRequest {
            if ending == .disconnected, blocks.count == 3 { return }
            #expect(destination == Self.server)
            #expect(header.payload.dropFirst(2).prefix(7) == Data([6]) + Data("Studio".utf8))
            let submit = header.payload.first == 1
            #expect(header.payload.count == (submit ? 212 : 108))
            reply(ATPPacketBuilder.responsePacket(
                transactionID: header.transactionID, sequenceNumber: 0, userBytes: 0,
                payload: submit ? Data([0, 6, 0, 0]) : Data(count: 58)
            ), socket: 244)
            if submit { pull(1) }
        }
        guard header.isResponse else { return }
        #expect(destination.socket == 243)
        if header.transactionID == 1 && retried {
            #expect(header.bitmapOrSeq == 1)
            #expect(header.payload == blocks[0][578..<1156])
            // Drop the first TRel, as can happen when the next pull arrives first.
            pull(2)
            return
        }
        current.append(header.payload)
        guard header.isEndOfMessage else { return }
        blocks.append(current)
        current = Data()
        if header.transactionID == 1 {
            retried = true
            pull(1, bitmap: 2)
        } else {
            if blocks.count < 3 || ending == .released {
                reply(ATPPacketBuilder.releasePacket(transactionID: header.transactionID))
            }
            if blocks.count < 3 { pull(header.transactionID + 1) }
        }
    }
}

extension EpsonSharedPrinterTests {
    @Test("Selective retry and lost releases preserve both SC 880 forks", arguments: SC880Host.Ending.allCases)
    fileprivate func pulls(ending: SC880Host.Ending) async throws {
        var pages = StyleWriterPrintFile()
        try pages.appendText(String(repeating: "abcdefghijklmnopqrstuvwxyz0123456789\n", count: 120))
        let job = pages.job(title: "report")
        let spool = try EpsonSpool(job: job, object: "Studio")
        let host = SC880Host(ending: ending)
        let link = PrinterLink(io: host, localAddress: AppleTalkAddress(network: 1, node: 2, socket: 251), object: "Studio")
        let driver = EpsonSharedPrinterDriver(lastReleaseWait: .milliseconds(300))
        if ending == .disconnected {
            // Nobody knows whether the last block arrived, so the job must not count as printed.
            await #expect(throws: EpsonSharedPrinterDriver.Failure.transferInterrupted) {
                try await driver.send(job, to: SC880Host.server, over: link, status: nil, progress: nil)
            }
        } else {
            try await driver.send(job, to: SC880Host.server, over: link, status: nil, progress: nil)
        }
        let blocks = await host.blocks
        try #require(blocks.count == 3)
        #expect(blocks[0] == Data([0, 6, 0, 0]) + spool.data.prefix(4616))
        #expect(blocks[1] == Data([0, 6, 4, 0]) + spool.data.dropFirst(4616))
        #expect(blocks[2] == Data([0, 6, 4, 0]) + spool.resources)
    }
}
