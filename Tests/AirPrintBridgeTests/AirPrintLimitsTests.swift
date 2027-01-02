// AirPrintLimitsTests.swift
// AirPrintBridgeTests
//
// Regression tests for raster limits, job retention, hold timeouts and job ownership.

import AppleTalkCore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import PAPProtocol
import TestSupport
import Testing
import ClassicMacFormats
import Utilities
@testable import AirPrintBridge
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@Suite("AirPrint Limits")
struct AirPrintLimitsTests {

    /// An IPP server that is not listening; requests go straight to its HTTP dispatcher.
    private func makeServer(holdTimeout: Int32 = 60, printing: Duration = .zero) throws -> AirPrintIPPServer {
        let printer = AirPrintBridgedPrinterConfig(
            displayName: "Lab", appleTalkTarget: "Lab:LaserWriter", printerType: .laserWriter,
            address: "65280.50.251", colorSupported: false, enabled: true
        )
        let configuration = try AirPrintBridgeConfiguration.build(
            bindHost: "127.0.0.1", port: 0, enableBonjour: false, printers: [printer]
        )
        return AirPrintIPPServer(configuration: configuration, multipleOperationTimeout: holdTimeout, deliverJob: { job in
            try await Task.sleep(for: printing)
            return (job.documentData.count, 2, "ok")
        })
    }

    private func send(
        _ operation: IPPOperation,
        to server: AirPrintIPPServer,
        from address: String = "192.168.1.5",
        printer: String = "lab",
        user: String? = nil,
        jobID: Int32? = nil,
        extra: [IPPAttribute] = [],
        data: Data = Data()
    ) async throws -> IPPMessage {
        var attributes = [
            IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
            IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
            IPPAttribute(name: "printer-uri", value: .uri("ipp://127.0.0.1/printers/\(printer)")),
        ]
        if let jobID { attributes.append(IPPAttribute(name: "job-id", value: .integer(jobID))) }
        if let user { attributes.append(IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage(user))) }
        let request = IPPMessage(
            version: .v2_0, operation: operation, requestID: 1,
            groups: [IPPAttributeGroup(tag: .operationAttributes, attributes: attributes + extra)], data: data
        )
        let response = await server.handleHTTPRequest(
            method: .POST, uri: "/printers/\(printer)", hostHeader: nil, contentType: "application/ipp", remoteAddress: address, body: request.encode()
        )
        return try IPPMessage.decode(from: response.body)
    }

    private func createJob(on server: AirPrintIPPServer, user: String? = nil) async throws -> Int32 {
        try #require(try await send(.createJob, to: server, user: user).jobAttributes?.intValue(for: "job-id"))
    }

    private let lastDocument = [
        IPPAttribute(name: "last-document", value: .boolean(true)),
        IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain")),
    ]

    @Test("Requests without the IPP content type are refused", arguments: [nil, "text/plain", "application/x-www-form-urlencoded"])
    func contentType(_ type: String?) async throws {
        let response = try await makeServer().handleHTTPRequest(
            method: .POST, uri: "/printers/lab", hostHeader: nil, contentType: type, remoteAddress: "192.168.1.5", body: Data()
        )
        #expect(response.status == .unsupportedMediaType)
    }

    @Test("Only names that can mean this computer are answered", arguments: [
        (nil, true), ("192.168.1.9:8631", true), ("[fe80::1%25en0]:631", true), ("[::1]", true), ("localhost:8631", true),
        ("Studio.local.:631", true), ("studio", true), ("studio.lan", true), ("mac.example.com:8631", true), ("Print.example.com.", true),
        ("printer.example.com:8631", false), ("192.168.1.9.example.com", false), ("local.example.com", false), ("[example.com]", false),
    ] as [(String?, Bool)])
    func ownNames(host: String?, isOwn: Bool) {
        #expect(AirPrintIPPServer.isOwnHost(host, ownNames: ["Mac.example.com", "print.example.com."]) == isOwn)
    }

    @Test("A request for another computer's name gets no answer from the printers", arguments: [HTTPMethod.GET, .POST])
    func misdirectedRequest(method: HTTPMethod) async throws {
        let response = await (try makeServer()).handleHTTPRequest(
            method: method, uri: "/", hostHeader: "printer.example.com:8631", contentType: "application/ipp",
            remoteAddress: "192.168.1.5", body: Data()
        )
        #expect(response.status == .misdirectedRequest)
    }

    @Test("A message with very many values or groups is refused")
    func itemLimit() throws {
        let header: [UInt8] = [2, 0, 0, 0x0B, 0, 0, 0, 1]
        func message(values: Int) -> Data {
            Data(header + [1, 0x21, 0, 1, 0x61, 0, 4, 0, 0, 0, 1])
                + Data((1..<values).flatMap { _ in [0x21, 0, 0, 0, 4, 0, 0, 0, 1] as [UInt8] }) + Data([3])
        }
        // One group and its values
        let most = IPPMessage.maxItemCount - 1
        #expect(try IPPMessage.decode(from: message(values: most)).groups[0].attributes[0].values.count == most)
        #expect(throws: IPPCodecError.self) { try IPPMessage.decode(from: message(values: most + 1)) }
        let groups = Data(header + [UInt8](repeating: 2, count: IPPMessage.maxItemCount + 1) + [3])
        #expect(throws: IPPCodecError.self) { try IPPMessage.decode(from: groups) }
    }

    @Test("The printer says that it prints every page, and offers only formats it can decode")
    func advertisedFeatures() async throws {
        let attributes = try await send(.getPrinterAttributes, to: makeServer()).groups.flatMap(\.attributes)
        #expect(attributes.first { $0.name == "page-ranges-supported" }?.values == [.boolean(false)])
        #expect(!attributes.contains { $0.name == "overrides-supported" })
        let formats = attributes.first { $0.name == "document-format-supported" }?.values ?? []
        #expect(formats.contains(.mimeMediaType("image/urf")))
        #expect(formats.contains(.mimeMediaType("image/jpeg")) == AirPrintJobRenderer.canDecodeJPEG)
    }

    @Test("A4 and Legal pages ask for their own paper, and Letter pages change nothing")
    func paperSizes() async {
        await onOwnThreads {
            func encode(_ sizes: [(Int, Int)]) -> String {
                let pages = sizes.map { RasterPage(width: $0.0, height: $0.1, dpiX: 72, dpiY: 72) }
                return String(decoding: PostScriptPageEncoder.encode(pages, title: "T"), as: UTF8.self)
            }
            #expect(!encode([(612, 792)]).contains("setpagedevice"))
            let a4 = encode([(595, 842), (595, 842)])
            #expect(a4.components(separatedBy: "/PageSize [595 842]").count == 2)
            #expect(a4.contains("595.00 842.00 scale"))
            // Back to Letter for the second page.
            #expect(encode([(612, 1008), (612, 792)]).contains("/PageSize [612 792]"))
        }
    }

    @Test("Transparent areas print white", arguments: [ClassicPrinterType.laserWriter, .imageWriterII])
    func transparency(printer: ClassicPrinterType) async throws {
        try await onOwnThreads {
            var clear = RasterPage(width: 144, height: 144, dpiX: 72, dpiY: 72)
            for i in clear.rgba.indices { clear.rgba[i] = 0 }
            let white = RasterPage(width: 144, height: 144, dpiX: 72, dpiY: 72)
            func render(_ page: RasterPage) throws -> Data {
                try AirPrintJobRenderer.render(
                    documentData: RasterPageEncoder.encodePNG(page), declaredMimeType: "image/png",
                    title: "T", targetPrinterType: printer, colorMode: false
                ).wireData
            }
            let (clearJob, whiteJob) = try (render(clear), render(white))
            #expect(clearJob == whiteJob)
        }
    }

    @Test("Another computer or user cannot cancel or add to a job")
    func ownership() async throws {
        let server = try makeServer()
        let job = try await createJob(on: server, user: "alice")
        #expect(try await send(.cancelJob, to: server, from: "192.168.1.6", user: "alice", jobID: job).statusCode == .clientErrorNotAuthorized)
        #expect(try await send(.cancelJob, to: server, user: "bob", jobID: job).statusCode == .clientErrorNotAuthorized)
        #expect(try await send(.sendDocument, to: server, from: "192.168.1.6", jobID: job, extra: lastDocument, data: Data("x".utf8)).statusCode == .clientErrorNotAuthorized)
        #expect(try await send(.cancelJob, to: server, user: "alice", jobID: job).statusCode == .successfulOK)

        // The computer that runs the bridge may cancel any job.
        let second = try await createJob(on: server, user: "alice")
        #expect(try await send(.cancelJob, to: server, from: "127.0.0.1", jobID: second).statusCode == .successfulOK)
    }

    @Test("Shutting down prints the accepted jobs, waiting ones too, and takes no new ones", .timeLimit(.minutes(1)))
    func finishAcceptedJobs() async throws {
        let server = try makeServer(printing: .milliseconds(300))
        _ = try await server.start()
        let format = [IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain"))]
        for _ in 0..<2 {
            #expect(try await send(.printJob, to: server, extra: format, data: Data("x".utf8)).statusCode == .successfulOK)
        }
        let finishing = Task { await server.finishAcceptedJobs() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await send(.printJob, to: server, extra: format, data: Data("x".utf8)).statusCode == .serverErrorNotAcceptingJobs)
        await finishing.value
        let states = await server.listTrackedJobs().map(\.state)
        await server.stop()
        #expect(states == [.completed, .completed])
    }

    @Test("A finished job accepts no more documents")
    func sendToFinishedJob() async throws {
        let server = try makeServer()
        let job = try await createJob(on: server)
        #expect(try await send(.cancelJob, to: server, jobID: job).statusCode == .successfulOK)
        #expect(try await send(.sendDocument, to: server, jobID: job, extra: lastDocument, data: Data("x".utf8)).statusCode == .clientErrorNotPossible)
    }

    @Test("A held job without documents is aborted after the advertised timeout", .timeLimit(.minutes(1)))
    func holdTimeout() async throws {
        let server = try makeServer(holdTimeout: 1)
        let job = try await createJob(on: server)
        var state = Int32(IPPJobState.pendingHeld.rawValue)
        while state == Int32(IPPJobState.pendingHeld.rawValue) {
            try await Task.sleep(for: .milliseconds(100))
            state = try #require(try await send(.getJobAttributes, to: server, jobID: job).jobAttributes?.intValue(for: "job-state"))
        }
        #expect(state == Int32(IPPJobState.aborted.rawValue))
    }

    @Test("Unfinished jobs are limited and finished ones are forgotten after a while")
    func jobLimits() async throws {
        let server = try makeServer()
        let first = try await createJob(on: server)
        for _ in 1..<100 { _ = try await createJob(on: server) }
        #expect(try await send(.createJob, to: server).statusCode == .serverErrorBusy)

        // Finish more jobs than the history keeps.
        for job in first..<(first + 100) {
            _ = try await send(.cancelJob, to: server, jobID: job)
        }
        for _ in 0..<150 {
            let job = try await createJob(on: server)
            _ = try await send(.cancelJob, to: server, jobID: job)
        }
        #expect(try await send(.getJobAttributes, to: server, jobID: first).statusCode == .clientErrorNotFound)
    }

    @Test("Raster headers that claim enormous pages are refused")
    func hugeRasterPage() {
        // URF page header: bits per pixel, color space, duplex, quality, 8 reserved bytes,
        // then big-endian width, height and resolution.
        func number(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        let header = [8, 0, 1, 4] + [UInt8](repeating: 0, count: 8) + number(20_000) + number(20_000) + number(300)
        let stream = Data(AppleURFCodec.fileMagic + number(1) + header + [UInt8](repeating: 0, count: 8))
        #expect(throws: AirPrintRasterError.self) { try AppleURFCodec.decode(stream) }
    }

    @Test("A page of many feet is made smaller instead of taking gigabytes", .timeLimit(.minutes(5)))
    func veryLongPage() async throws {
        try await onOwnThreads {
            // 8 by 90 inches, in grays that change too often to be compressed
            var page = RasterPage(width: 576, height: 6_480, dpiX: 72, dpiY: 72)
            for index in page.rgba.indices where index % 4 != 3 { page.rgba[index] = UInt8(index / 4 * 7_919 % 251) }
            let job = try AirPrintJobRenderer.render(
                documentData: AppleURFCodec.encode([page], colorSpace: .sGray), declaredMimeType: "image/urf",
                title: "Banner", targetPrinterType: .epsonStylus, colorMode: false
            )
            // One bit for each of 2,880 by 7,920 dots, and the commands between them
            #expect(job.wireData.count < 2_880 * 7_920 / 8 * 5 / 4)
        }
    }

    @Test("Blank pages in a few bytes cannot expand without limit")
    func manyBlankPages() throws {
        let page = RasterPage(width: 100, height: 100, dpiX: 72, dpiY: 72)
        let stream = AppleURFCodec.encode(Array(repeating: page, count: 20), colorSpace: .sGray)
        var count = 0
        #expect(throws: AirPrintRasterError.jobTooLarge) {
            try AppleURFCodec.decode(stream, limits: RasterJobLimits(maxPages: 5, maxTotalPixels: .max)) { _ in count += 1 }
        }
        #expect(count == 5)
    }

    // MARK: - Shared PAP socket

    /// An AppleTalk network without printers that records who uses the socket.
    private actor SilentIO: AppleTalkDatagramIO {
        /// Node that answers name lookups, if any. Nothing else is answered.
        private let namedNode: UInt8?
        private var replies: [AppleTalkDatagram] = []

        init(namedNode: UInt8? = nil) { self.namedNode = namedNode }

        private var readers = 0
        private(set) var mostReaders = 0
        private(set) var contactedNodes: Set<UInt8> = []

        func open(interface: String, promiscuous: Bool) async throws {}
        func close() async {}
        func setLocalAddress(network: UInt16, node: UInt8) async throws {}
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
            contactedNodes.insert(destination.node)
            guard let namedNode, protocolType == DDPConstants.protocolNBP else { return }
            let lookup = AppleTalkDatagram(
                sourceNet: 65_280, sourceNode: 1, sourceSocket: sourceSocket,
                destinationNet: destination.network, destinationNode: destination.node, destinationSocket: destination.socket,
                protocolType: protocolType, payload: payload
            )
            let reply = NBPResponder.reply(
                to: lookup, at: AppleTalkAddress(network: 65_280, node: namedNode, socket: 2), localZone: nil,
                isNonExtendedLink: false, names: [NBPRegisteredName(object: "Lab", type: "LaserWriter", zone: "*", socket: 251)]
            )
            for packet in reply?.packets ?? [] {
                replies.append(AppleTalkDatagram(
                    sourceNet: 65_280, sourceNode: namedNode, sourceSocket: 2,
                    destinationNet: 65_280, destinationNode: 1, destinationSocket: sourceSocket,
                    protocolType: protocolType, payload: packet
                ))
            }
        }
        func sendDDPBatch(
            destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]
        ) async throws {
            contactedNodes.insert(destination.node)
        }
        func readDDP() async throws -> AppleTalkDatagram? {
            readers += 1
            mostReaders = max(mostReaders, readers)
            defer { readers -= 1 }
            if !replies.isEmpty { return replies.removeFirst() }
            try await Task.sleep(for: .milliseconds(10))
            return nil
        }
    }

    @Test("A numeric SC 880 queue stays on the cable that answered discovery")
    func sc880Interface() async throws {
        let printer = AirPrintBridgedPrinterConfig(
            displayName: "Lab", appleTalkTarget: "0.50.251", printerType: .epsonShared,
            interface: "lab", colorSupported: false, enabled: true
        )
        let lab = SilentIO()
        let office = SilentIO()
        let address = AppleTalkAddress(network: 65_280, node: 1, socket: 0x24)
        let bridge = AirPrintBridge(
            configuration: try AirPrintBridgeConfiguration.build(
                bindHost: "127.0.0.1", port: 0, enableBonjour: false, printers: [printer]
            ),
            clients: [
                AppleTalkClient(io: office, interface: "office", address: address),
                AppleTalkClient(io: lab, interface: "lab", address: address),
            ]
        )
        _ = try await bridge.start()
        _ = await bridge.probeAppleTalkPrinterStatus(printer)
        await bridge.stop()
        #expect(await !lab.contactedNodes.isEmpty)
        #expect(await office.contactedNodes.isEmpty)
    }

    @Test("Jobs for two printers use the shared reply socket one after the other", .timeLimit(.minutes(1)))
    func serializedPAPAccess() async throws {
        let printers = [50, 51].map { node in
            AirPrintBridgedPrinterConfig(
                displayName: "Lab \(node)", appleTalkTarget: "65280.\(node).251", printerType: .laserWriter,
                address: "65280.\(node).251", colorSupported: false, enabled: true
            )
        }
        let io = SilentIO()
        let bridge = AirPrintBridge(
            configuration: try AirPrintBridgeConfiguration.build(
                bindHost: "127.0.0.1", port: 0, enableBonjour: false, printers: printers
            ),
            clients: [AppleTalkClient(
                io: io, interface: "silent", address: AppleTalkAddress(network: 65_280, node: 1, socket: 0x24)
            )]
        )
        _ = try await bridge.start()
        func startJob(_ index: Int) -> Task<Void, any Error> {
            Task {
                _ = try await bridge.renderAndForwardViaAppleTalk(AirPrintSubmittedJob(
                    jobID: Int32(index), recordID: UUID(), printer: printers[index], jobName: "Job",
                    requestingUser: "user", remoteAddress: "127.0.0.1", documentFormat: "text/plain",
                    colorRequested: false, copies: 1, documentData: Data("Hello".utf8)
                ))
            }
        }
        func waitForContact(with node: UInt8) async throws {
            while await !io.contactedNodes.contains(node) { try await Task.sleep(for: .milliseconds(10)) }
        }

        // The first printer never answers, so its job keeps the socket until it is cancelled.
        let first = startJob(0)
        try await waitForContact(with: 50)
        let second = startJob(1)
        _ = await bridge.probeAppleTalkPrinterStatus(printers[1])
        try await Task.sleep(for: .milliseconds(300))
        #expect(await !io.contactedNodes.contains(51))

        first.cancel()
        try await waitForContact(with: 51)
        second.cancel()
        _ = await (first.result, second.result)
        #expect(await io.mostReaders == 1)
        await bridge.stop()
    }

    @Test("A printer that got a new address is found by its name", .timeLimit(.minutes(1)))
    func movedPrinter() async throws {
        let printer = AirPrintBridgedPrinterConfig(
            displayName: "Lab", appleTalkTarget: "Lab:LaserWriter", printerType: .laserWriter,
            address: "65280.50.251", colorSupported: false, enabled: true
        )
        let io = SilentIO(namedNode: 77)
        let bridge = AirPrintBridge(
            configuration: try AirPrintBridgeConfiguration.build(
                bindHost: "127.0.0.1", port: 0, enableBonjour: false, printers: [printer]
            ),
            clients: [AppleTalkClient(
                io: io, interface: "silent", address: AppleTalkAddress(network: 65_280, node: 1, socket: 0x24)
            )]
        )
        _ = try await bridge.start()
        let status = Task { await bridge.probeAppleTalkPrinterStatus(printer) }
        while await !io.contactedNodes.contains(77) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await !io.contactedNodes.contains(50))
        status.cancel()
        _ = await status.value
        await bridge.stop()
    }

    @Test("A job prints on the printer it was created on, and the other one stays free", .timeLimit(.minutes(1)))
    func jobSentToAnotherPrinter() async throws {
        let printers = ["Alpha", "Beta"].map {
            AirPrintBridgedPrinterConfig(
                displayName: $0, appleTalkTarget: "\($0):LaserWriter", printerType: .laserWriter, colorSupported: false, enabled: true
            )
        }
        let server = AirPrintIPPServer(
            configuration: try AirPrintBridgeConfiguration.build(bindHost: "127.0.0.1", port: 0, enableBonjour: false, printers: printers),
            deliverJob: { job in (job.documentData.count, 1, job.printer.id) }
        )
        _ = try await server.start()
        let text = IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain"))
        let last = IPPAttribute(name: "last-document", value: .boolean(true))
        for operation in [IPPOperation.sendDocument, .closeJob] {
            let id = try #require(try await send(.createJob, to: server, printer: "alpha").jobAttributes?.intValue(for: "job-id"))
            if operation == .closeJob {
                let more = IPPAttribute(name: "last-document", value: .boolean(false))
                _ = try await send(.sendDocument, to: server, printer: "alpha", jobID: id, extra: [text, more], data: Data("x".utf8))
            }
            let reply = try await send(operation, to: server, printer: "beta", jobID: id, extra: [text, last], data: Data("x".utf8))
            #expect(reply.statusCode == .successfulOK)
        }
        _ = try await send(.printJob, to: server, printer: "beta", extra: [text], data: Data("y".utf8))
        while await server.listTrackedJobs().contains(where: { $0.state != .completed }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await Set(server.listTrackedJobs().map { "\($0.jobID) \($0.printerSlug)" }) == ["1 alpha", "2 alpha", "3 beta"])
        await server.stop()
    }

    @Test("The printer icon is a valid picture")
    func printerIcon() async throws {
        let server = try makeServer()
        let response = await server.handleHTTPRequest(
            method: .GET, uri: "/printers/lab/icon.png", hostHeader: nil, contentType: nil, remoteAddress: "127.0.0.1", body: Data()
        )
        let icon = try MacPNGDecoder.decode(response.body)
        #expect(icon.width == 128)
    }

    @Test("Tall pictures fit on one page", arguments: [ClassicPrinterType.imageWriterII, .imageWriterLQ, .deskWriter])
    func tallPicture(printer: ClassicPrinterType) async throws {
        try await onOwnThreads {
            var picture = RasterPage(width: 300, height: 1_500, dpiX: 72, dpiY: 72)
            for y in 0..<picture.height { picture.setPixel(x: 5, y: y, color: .black) }
            let job = try AirPrintJobRenderer.render(
                documentData: RasterPageEncoder.encodePNG(picture), declaredMimeType: "image/png", title: "T",
                targetPrinterType: printer, colorMode: false
            )
            #expect(job.pageCount == 1)
            if printer != .deskWriter {
                let model: ImageWriterModel = printer == .imageWriterLQ ? .imageWriterLQ : .imageWriterII
                #expect(ImageWriterDecoder(options: ImageWriterDecoderOptions(model: model)).decode(job.wireData).pages.count == 1)
            }
        }
    }

    @Test("A page of any offered size prints on one sheet", arguments: [
        ClassicPrinterType.imageWriterII, .imageWriterLQ, .deskWriter,
    ], [(name: "Letter", height: 11.0, paper: 2), ("Legal", 14.0, 3), ("A4", 11.69, 26)])
    func wholeSheet(printer: ClassicPrinterType, sheet: (name: String, height: Double, paper: Int)) async throws {
        try await onOwnThreads {
            let isA4 = sheet.name == "A4"
            var page = RasterPage(width: isA4 ? 595 : 612, height: isA4 ? 842 : Int(sheet.height * 72), dpiX: 72, dpiY: 72)
            for y in 0..<page.height { page.setPixel(x: 100, y: y, color: .black) }
            let job = try AirPrintJobRenderer.render(
                documentData: AppleURFCodec.encode([page, page]), declaredMimeType: "image/urf", title: "T",
                targetPrinterType: printer, colorMode: false
            )
            #expect(job.pageCount == 2)
            if printer == .deskWriter {
                #expect(job.wireData.range(of: Data("\u{1B}&l\(sheet.paper)A".utf8)) != nil)
                let rows = String(decoding: job.wireData, as: Unicode.ASCII.self).components(separatedBy: "\u{1B}*b").count / 2
                // pcl3 leaves 0.1 inches above and 0.57 below.
                #expect(Double(rows) / 150 <= sheet.height - 0.66)
                #expect(Double(rows) / 150 > sheet.height - 0.9) // Legal is made smaller to fit in the width.
            } else {
                let length = String(Int((sheet.height * 144).rounded()))
                #expect(job.wireData.range(of: Data("\u{1B}H\(length.count < 4 ? "0" : "")\(length)".utf8)) != nil)
                let model: ImageWriterModel = printer == .imageWriterLQ ? .imageWriterLQ : .imageWriterII
                let pages = ImageWriterDecoder(options: ImageWriterDecoderOptions(model: model)).decode(job.wireData).pages
                #expect(pages.count == 2)
                // The line feeds leave the head above the next sheet, where the form feed would throw it out.
                let feeds = job.wireData.split(separator: 0x0C).map { $0.filter { $0 == 0x0A }.count }
                #expect(feeds.allSatisfy { Double($0) / 9 < sheet.height }, "\(feeds)")
            }
        }
    }

    @Test("A color DeskWriter gets the three inks that it has")
    func deskWriterInks() async throws {
        try await onOwnThreads {
            let page = RasterPage(width: 612, height: 792, dpiX: 72, dpiY: 72)
            let job = try AirPrintJobRenderer.render(
                documentData: RasterPageEncoder.encodePNG(page), declaredMimeType: "image/png", title: "T",
                targetPrinterType: .deskWriter, colorMode: true
            )
            #expect(job.wireData.range(of: Data("\u{1B}*r-3U".utf8)) != nil)
        }
    }

    @Test("AirPrint does not offer a printer without a driver")
    func refusesPrinterWithoutDriver() throws {
        func build(enabled: Bool) throws -> AirPrintBridgeConfiguration {
            try .build(
                printers: [AirPrintBridgedPrinterConfig(
                    displayName: "Inkjet", appleTalkTarget: "Inkjet:ColorStyleWriter2400",
                    printerType: .styleWriter, enabled: enabled
                )],
                requireActivePrinters: false
            )
        }
        try PrinterDrivers.$registered.withValue([PAPPrinterDriver()]) {
            #expect(throws: PrintBackendError.printerNotSupported(.styleWriter)) { try build(enabled: true) }
            try #expect(build(enabled: false).activePrinters.isEmpty)
        }
        #expect(try build(enabled: true).activePrinters.count == 1)
    }

    @Test("Of the shared StyleWriters, only the StyleWriter II is offered without color")
    func styleWriterColor() {
        for (type, color) in [("StyleWriterII", false), ("ColorStyleWriter2400", true)] {
            let printer = AirPrintBridgedPrinterConfig(
                displayName: "Inkjet", appleTalkTarget: "Inkjet:\(type)", printerType: .styleWriter
            )
            #expect(printer.colorSupported == color)
        }
    }

    @Test("A document that takes longer than the time limit for the next operation still prints", .timeLimit(.minutes(1)))
    func slowUpload() async throws {
        let server = try makeServer(holdTimeout: 1)
        let port = try await server.start()
        let job = try #require(
            try await send(.createJob, to: server, from: "127.0.0.1").jobAttributes?.intValue(for: "job-id")
        )
        let request = IPPMessage(
            version: .v2_0, operation: .sendDocument, requestID: 1,
            groups: [IPPAttributeGroup(tag: .operationAttributes, attributes: [
                IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
                IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
                IPPAttribute(name: "printer-uri", value: .uri("ipp://127.0.0.1/printers/lab")),
                IPPAttribute(name: "job-id", value: .integer(job)),
            ] + lastDocument)], data: Data(repeating: 0x41, count: 8000)
        ).encode()
        let connection = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: Int(port)).get()
        let head = "POST /printers/lab HTTP/1.1\r\nHost: a\r\nContent-Type: application/ipp\r\nContent-Length: \(request.count)\r\n\r\n"
        try await connection.writeAndFlush(ByteBuffer(string: head)).get()
        try await connection.writeAndFlush(ByteBuffer(bytes: request.prefix(4000))).get()
        try await Task.sleep(for: .milliseconds(2500))
        #expect(await server.listTrackedJobs().first?.state == .pendingHeld)
        try await connection.writeAndFlush(ByteBuffer(bytes: request.dropFirst(4000))).get()
        while await server.listTrackedJobs().first?.state != .completed { try await Task.sleep(for: .milliseconds(20)) }
        // Without an upload the limit still holds.
        _ = try await send(.createJob, to: server, from: "127.0.0.1")
        while await server.listTrackedJobs().contains(where: { $0.state == .pendingHeld }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try? await connection.close().get()
        await server.stop()
    }

    @Test("Completed jobs are listed newest first, with their pages")
    func completedJobs() async throws {
        let server = try makeServer()
        _ = try await server.start()
        for _ in 0..<3 {
            _ = try await send(.printJob, to: server, extra: [lastDocument[1]], data: Data("x".utf8))
        }
        while await server.listTrackedJobs().contains(where: { $0.state != .completed }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        func list(_ extra: [IPPAttribute]) async throws -> [IPPAttributeGroup] {
            let all = IPPAttribute(name: "requested-attributes", value: .keyword("all"))
            return try await send(
                .getJobs, to: server, extra: [IPPAttribute(name: "which-jobs", value: .keyword("completed")), all] + extra
            ).groups.filter { $0.tag == .jobAttributes }
        }
        #expect(try await list([]).compactMap { $0.intValue(for: "job-id") } == [3, 2, 1])
        let newest = try await list([IPPAttribute(name: "limit", value: .integer(1))])
        #expect(newest.compactMap { $0.intValue(for: "job-id") } == [3])
        #expect(newest.first?.intValue(for: "job-impressions-completed") == 2)
        await server.stop()
    }

    @Test("Of two jobs that end in the same second, the later one is listed first")
    func completionOrder() async throws {
        let server = try makeServer()
        _ = try await server.start()
        func waitUntilCompleted(_ id: Int32) async throws {
            while await !server.listTrackedJobs().contains(where: { $0.jobID == id && $0.state == .completed }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let first = try await createJob(on: server)
        _ = try await send(.printJob, to: server, extra: lastDocument, data: Data("x".utf8))
        try await waitUntilCompleted(first + 1)
        _ = try await send(.sendDocument, to: server, jobID: first, extra: lastDocument, data: Data("x".utf8))
        try await waitUntilCompleted(first)
        let jobs = try await send(
            .getJobs, to: server, extra: [IPPAttribute(name: "which-jobs", value: .keyword("completed"))]
        ).groups.filter { $0.tag == .jobAttributes }
        #expect(jobs.compactMap { $0.intValue(for: "job-id") } == [first, first + 1])
        await server.stop()
    }

    #if canImport(CoreGraphics)
    /// The page is 200 by 100 points with a black square in its lower left corner.
    @Test("A page with /Rotate is turned clockwise", arguments: [
        (0, 200, 100, 10, 90), (90, 100, 200, 10, 10), (180, 200, 100, 190, 10), (270, 100, 200, 90, 190),
    ])
    func rotatedPage(degrees: Int, width: Int, height: Int, squareX: Int, squareY: Int) throws {
        let objects = [
            "<</Type/Catalog/Pages 2 0 R>>",
            "<</Type/Pages/Kids[3 0 R]/Count 1>>",
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 100]/Rotate \(degrees)/Contents 4 0 R/Resources<<>>>>",
            "<</Length 14>>stream\n0 0 20 20 re f\nendstream",
        ]
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\(object)\nendobj\n"
        }
        let table = pdf.utf8.count
        pdf += "xref\n0 5\n0000000000 65535 f \n"
        for offset in offsets { pdf += String(repeating: "0", count: 10 - "\(offset)".count) + "\(offset) 00000 n \n" }
        pdf += "trailer<</Size 5/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF\n"
        var pages: [RasterPage] = []
        try AirPrintJobRenderer.rasterizePDFViaCoreGraphics(Data(pdf.utf8), dpi: 72) { pages.append($0) }
        let page = try #require(pages.first)
        #expect(page.width == width)
        #expect(page.height == height)
        func isBlack(_ x: Int, _ y: Int) -> Bool { page.rgba[(y * page.width + x) * 4] < 100 }
        #expect(isBlack(squareX, squareY))
        #expect(!isBlack(width - 1 - squareX, height - 1 - squareY))
    }

    @Test("A wide PDF page keeps its proportions on a StyleWriter")
    func wideStyleWriterPage() async throws {
        try await onOwnThreads {
            let pdf = NSMutableData()
            var legal = CGRect(x: 0, y: 0, width: 1008, height: 612)
            let consumer = try #require(CGDataConsumer(data: pdf as CFMutableData))
            let context = try #require(CGContext(consumer: consumer, mediaBox: &legal, nil))
            context.beginPDFPage(nil)
            context.fill(legal) // Black
            context.endPDFPage()
            context.closePDF()
            let job = try AirPrintJobRenderer.render(
                documentData: pdf as Data, declaredMimeType: "application/pdf", title: "Wide",
                targetPrinterType: .styleWriter, colorMode: false
            )
            let page = try #require(StyleWriterPrintFile(dataFork: job.wireData)?.pages.first)
            let picture = try #require(MacPICTDecoder.decode(page))
            let dark = (0..<picture.height).filter { picture.rgba[($0 * picture.width + 288) * 4] < 100 }.count
            #expect(abs(dark - 576 * 612 / 1008) <= 2)
        }
    }
    #endif

    @Test("A StyleWriter gets one picture per page, in grays or colors")
    func styleWriterPages() async throws {
        try await onOwnThreads {
            var picture = RasterPage(width: 300, height: 1_500, dpiX: 72, dpiY: 72)
            for y in 0..<picture.height { picture.setPixel(x: 5, y: y, color: .black) }
            for color in [false, true] {
                let job = try AirPrintJobRenderer.render(
                    documentData: RasterPageEncoder.encodePNG(picture), declaredMimeType: "image/png", title: "Tall",
                    targetPrinterType: .styleWriter, colorMode: color
                )
                #expect(job.pageCount == 1)
                #expect(StyleWriterPrintFile(dataFork: job.wireData)?.pages.count == 1)
            }
            let text = try AirPrintJobRenderer.render(
                documentData: Data("One\u{0C}Two".utf8), declaredMimeType: "text/plain", title: "Notes",
                targetPrinterType: .styleWriter, colorMode: false
            )
            #expect(text.pageCount == 2)
        }
    }

    @Test("SC 880 keeps marks inside its advertised Letter margins")
    func sc880Sheet() async throws {
        try await onOwnThreads {
            var sheet = RasterPage(width: 612, height: 792, dpiX: 72, dpiY: 72)
            for y in 12..<17 { for x in 12..<17 { sheet.setPixel(x: x, y: y, color: .pureBlack) } }
            let job = try AirPrintJobRenderer.render(
                documentData: PWGRasterCodec.encode([sheet], colorSpace: .sRGB, bitsPerColor: 8),
                declaredMimeType: "image/pwg-raster", title: "Sheet", targetPrinterType: .epsonShared, colorMode: false
            )
            let file = try #require(StyleWriterPrintFile(dataFork: job.wireData))
            #expect(file.model == .epsonShared)
            let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
            #expect(picture.width == 594 && picture.height == 743)
            #expect(picture.rgba[(5 * picture.width + 5) * 4] < 128)
        }
    }

    @Test("A LaserWriter 300 gets its own page, and a sheet keeps its margins")
    func laserWriter300Sheet() async throws {
        try await onOwnThreads {
            var sheet = RasterPage(width: 612, height: 792, dpiX: 72, dpiY: 72)
            for y in 50..<60 { for x in 0..<612 { sheet.setPixel(x: x, y: y, color: .pureBlack) } }
            let job = try AirPrintJobRenderer.render(
                documentData: PWGRasterCodec.encode([sheet], colorSpace: .sRGB, bitsPerColor: 8),
                declaredMimeType: "image/pwg-raster", title: "Sheet", targetPrinterType: .laserWriter300, colorMode: false
            )
            let file = try #require(StyleWriterPrintFile(dataFork: job.wireData))
            #expect(file.model == .laserWriter300)
            // The printable area starts 14 points below the top of the sheet.
            let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
            let dark = (0..<picture.height).filter { picture.rgba[($0 * picture.width + 288) * 4] < 128 }
            #expect(Set(37..<46).isSubset(of: dark) && dark.count <= 10, "\(dark)")
        }
    }
}
