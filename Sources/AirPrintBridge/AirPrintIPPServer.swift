// AirPrintIPPServer.swift
// AirPrintBridge
//
// SwiftNIO (`NIOHTTP1` + `NIOPosix`) HTTP/1.1 IPP 2.0 server exposing one or more
// Classic AppleTalk printers to modern AirPrint (iOS / iPadOS / macOS) and IPP Everywhere
// clients at `/printers/<slug>` (plus `/` and `/ipp/print` default endpoints).
//
// Authoritative specifications:
// - RFC 8010: Internet Printing Protocol/1.1: Encoding and Transport (§4 HTTP/1.1 Transport,
//   `POST`, `Content-Type: application/ipp`, `Expect: 100-continue`, chunked transfer encoding)
// - RFC 8011: Internet Printing Protocol/1.1: Model and Semantics:
//   - `Get-Printer-Attributes` (§3.2.5)
//   - `Validate-Job` (§3.2.3)
//   - `Print-Job` (§3.2.1)
//   - `Create-Job` (§3.2.4) & `Send-Document` (§3.3.1)
//   - `Get-Jobs` (§3.2.6) & `Get-Job-Attributes` (§3.3.4)
//   - `Cancel-Job` (§3.3.3)
// - PWG 5100.11: `Cancel-My-Jobs` (`0x0039`), `Close-Job` (`0x003B`)
// - PWG 5100.13: `Identify-Printer` (`0x003C`)
// - PWG 5100.14 (IPP Everywhere) & Apple AirPrint 1.4+:
//   `urf-supported`, `pwg-raster-document-resolution-supported`, `pwg-raster-document-type-supported`,
//   `media-col-default`, `media-col-ready`, `printer-uuid`, `ipp-features-supported`

#if !os(WASI)

public import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
public import PAPProtocol

// MARK: - Live Printer Status Probe Model

/// Live AppleTalk printer state reported into IPP `Get-Printer-Attributes`
/// (`printer-state` / `printer-state-reasons`, RFC 8011 §4.4.11–§4.4.12).
public struct AirPrintLivePrinterStatus: Equatable, Sendable {
    /// RFC 8011 §4.4.11 `printer-state`: `3` = idle, `4` = processing, `5` = stopped.
    public let state: Int32
    /// RFC 8011 §4.4.12 `printer-state-reasons` keywords (e.g. `["none"]`, `["media-empty-error"]`).
    public let reasons: [String]
    /// Human-readable status detail for `printer-state-message`.
    public let message: String

    public init(state: Int32 = 3, reasons: [String] = ["none"], message: String = "") {
        self.state = state
        self.reasons = reasons.isEmpty ? ["none"] : reasons
        self.message = message
    }

    /// Healthy idle printer.
    public static let idle = AirPrintLivePrinterStatus(state: 3, reasons: ["none"], message: "Ready")
}

// MARK: - Pluggable Job Submission Context

/// Submitted IPP job passed to the bridge's delivery closure for rendering and AppleTalk forwarding.
public struct AirPrintSubmittedJob: Sendable {
    public let jobID: Int32
    public let recordID: UUID
    public let printer: AirPrintBridgedPrinterConfig
    public let jobName: String
    public let requestingUser: String
    public let remoteAddress: String
    public let documentFormat: String
    public let colorRequested: Bool
    public let copies: Int
    public let documentData: Data

    public init(
        jobID: Int32,
        recordID: UUID,
        printer: AirPrintBridgedPrinterConfig,
        jobName: String,
        requestingUser: String,
        remoteAddress: String,
        documentFormat: String,
        colorRequested: Bool,
        copies: Int,
        documentData: Data
    ) {
        self.jobID = jobID
        self.recordID = recordID
        self.printer = printer
        self.jobName = jobName
        self.requestingUser = requestingUser
        self.remoteAddress = remoteAddress
        self.documentFormat = documentFormat
        self.colorRequested = colorRequested
        self.copies = copies
        self.documentData = documentData
    }
}

/// Callback invoked by ``AirPrintIPPServer`` to deliver a submitted IPP job to the target AppleTalk printer.
/// Returns the forwarded wire byte count and a concise completion detail string.
public typealias AirPrintJobDeliverer = @Sendable (AirPrintSubmittedJob) async throws -> (forwardedBytes: Int, detail: String)

/// Optional callback invoked to query live AppleTalk status for a bridged printer.
public typealias AirPrintStatusProber = @Sendable (AirPrintBridgedPrinterConfig) async -> AirPrintLivePrinterStatus

// MARK: - Server Errors

/// Errors raised when starting or operating ``AirPrintIPPServer``.
public enum AirPrintServerError: Error, LocalizedError, Sendable {
    case bindPermissionDenied(host: String, port: UInt16)
    case addressAlreadyInUse(host: String, port: UInt16)
    case bindFailed(String)
    case notStarted

    public var errorDescription: String? {
        switch self {
        case .bindPermissionDenied(let host, let port):
            return "Permission denied binding AirPrint IPP server to \(host):\(port). Use a port >= 1024 (e.g. 8631) without root."
        case .addressAlreadyInUse(let host, let port):
            return "AirPrint IPP port \(host):\(port) is already in use (CUPS or another server may be listening on it)."
        case .bindFailed(let reason):
            return "Failed to bind AirPrint IPP server: \(reason)"
        case .notStarted:
            return "AirPrint IPP server has not been started."
        }
    }
}

// MARK: - Internal Tracked Job Record

/// In-memory IPP job object tracking RFC 8011 job attributes and background delivery task.
struct IPPTrackedJob: Sendable {
    let jobID: Int32
    let recordID: UUID
    let printerSlug: String
    let printerName: String
    let printerType: ClassicPrinterType
    let jobName: String
    let requestingUser: String
    let remoteAddress: String
    var documentFormat: String
    var colorRequested: Bool
    var copies: Int
    var documentData: Data
    var state: IPPJobState
    var stateReason: String
    var createdUpTime: Int32
    var processingUpTime: Int32?
    var completedUpTime: Int32?
    var impressionsCompleted: Int32
    var forwardedBytes: Int
    var detail: String
    var createdAt: Date
    var deliveryTask: Task<Void, Never>?
}

// MARK: - SwiftNIO HTTP/1.1 IPP 2.0 Server Actor

/// SwiftNIO HTTP/1.1 IPP 2.0 server actor handling AirPrint and IPP Everywhere clients
/// completely off Swift's cooperative thread pool via `NIOPosix`.
public actor AirPrintIPPServer {
    private let logger = Logger(label: "com.codebutler.aftertalk.airprint.ipp")
    private let configuration: AirPrintBridgeConfiguration
    private let deliverJob: AirPrintJobDeliverer
    private let probeStatus: AirPrintStatusProber?
    private let onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var _boundPort: UInt16 = 0
    private let startDate = Date()

    private var printersBySlug: [String: AirPrintBridgedPrinterConfig] = [:]
    private var orderedPrinters: [AirPrintBridgedPrinterConfig] = []
    private var jobs: [Int32: IPPTrackedJob] = [:]
    private var nextJobID: Int32 = 1

    /// Create an IPP 2.0 HTTP/1.1 server for `configuration`.
    public init(
        configuration: AirPrintBridgeConfiguration,
        deliverJob: @escaping AirPrintJobDeliverer,
        probeStatus: AirPrintStatusProber? = nil,
        onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.deliverJob = deliverJob
        self.probeStatus = probeStatus
        self.onJobEvent = onJobEvent
        let active = configuration.activePrinters
        self.orderedPrinters = active
        for p in active {
            self.printersBySlug[p.id] = p
        }
    }

    /// Actual TCP port bound by the server (useful when `configuration.port == 0`).
    public var boundPort: UInt16 { _boundPort }

    /// Current active bridged printers served by this IPP server.
    public var activePrinters: [AirPrintBridgedPrinterConfig] { orderedPrinters }

    /// Start listening for HTTP/1.1 IPP 2.0 requests and return the bound TCP port.
    public func start() async throws -> UInt16 {
        if serverChannel != nil {
            return _boundPort
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let maxBody = configuration.maxRequestBodyBytes
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(
                    withPipeliningAssistance: true,
                    withErrorHandling: true
                ).flatMap {
                    channel.pipeline.addHandler(
                        AirPrintHTTPChannelHandler(server: self, maxBodyBytes: maxBody)
                    )
                }
            }
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: configuration.bindHost, port: Int(configuration.port)).get()
            let actualPort = UInt16(channel.localAddress?.port ?? Int(configuration.port))
            self.eventLoopGroup = group
            self.serverChannel = channel
            self._boundPort = actualPort
            logger.info("AirPrint IPP 2.0 server listening on \(configuration.bindHost):\(actualPort) (\(orderedPrinters.count) printer(s))")
            return actualPort
        } catch let ioError as IOError {
            try? await group.shutdownGracefully()
            if ioError.errnoCode == EACCES || ioError.errnoCode == EPERM {
                throw AirPrintServerError.bindPermissionDenied(host: configuration.bindHost, port: configuration.port)
            }
            if ioError.errnoCode == EADDRINUSE {
                throw AirPrintServerError.addressAlreadyInUse(host: configuration.bindHost, port: configuration.port)
            }
            throw AirPrintServerError.bindFailed(ioError.localizedDescription)
        } catch {
            try? await group.shutdownGracefully()
            throw AirPrintServerError.bindFailed(error.localizedDescription)
        }
    }

    /// Gracefully stop the IPP server, cancel in-flight job deliveries, and release the TCP socket.
    public func stop() async {
        for (id, var job) in jobs {
            job.deliveryTask?.cancel()
            job.deliveryTask = nil
            jobs[id] = job
        }
        if let channel = serverChannel {
            serverChannel = nil
            try? await channel.close().get()
        }
        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }
        _boundPort = 0
    }

    /// Snapshot of all tracked IPP jobs (newest first) for status/MCP inspection.
    public func listTrackedJobs() -> [AirPrintJobEvent] {
        jobs.values
            .sorted { $0.jobID > $1.jobID }
            .map { makeEvent(for: $0) }
    }

    // MARK: - HTTP Request Dispatch

    struct HTTPResponsePayload: Sendable {
        let status: HTTPResponseStatus
        let contentType: String
        let body: Data
    }

    func handleHTTPRequest(
        method: HTTPMethod,
        uri: String,
        hostHeader: String?,
        remoteAddress: String,
        body: Data
    ) async -> HTTPResponsePayload {
        let cleanPath = extractPath(from: uri)
        let hostForURL = resolveHostForURI(hostHeader: hostHeader)

        if method == .GET || method == .HEAD {
            let html = buildAdminHTML(path: cleanPath, host: hostForURL)
            let data = method == .HEAD ? Data() : Data(html.utf8)
            return HTTPResponsePayload(status: .ok, contentType: "text/html; charset=utf-8", body: data)
        }

        guard method == .POST else {
            return HTTPResponsePayload(
                status: .methodNotAllowed,
                contentType: "text/plain; charset=utf-8",
                body: Data("Method not allowed. Use POST with application/ipp.".utf8)
            )
        }

        // Decode RFC 8010 binary IPP request.
        let request: IPPMessage
        do {
            request = try IPPMessage.decode(from: body)
        } catch {
            logger.debug("Rejected malformed IPP request on \(cleanPath): \(error)")
            let errResp = IPPMessage.response(
                version: .v2_0,
                status: .clientErrorBadRequest,
                requestID: 1,
                statusMessage: "Malformed IPP request: \(error)"
            )
            return HTTPResponsePayload(status: .ok, contentType: "application/ipp", body: errResp.encode())
        }

        let response = await handleIPPRequest(
            request,
            path: cleanPath,
            hostForURI: hostForURL,
            remoteAddress: remoteAddress
        )
        return HTTPResponsePayload(status: .ok, contentType: "application/ipp", body: response.encode())
    }

    // MARK: - IPP 2.0 Operation Dispatch (RFC 8011 §3)

    private func handleIPPRequest(
        _ request: IPPMessage,
        path: String,
        hostForURI: String,
        remoteAddress: String
    ) async -> IPPMessage {
        // RFC 8011 §3.1.8: support IPP 1.0, 1.1, and 2.x; reject unsupported major versions.
        guard request.version.major == 1 || request.version.major == 2 else {
            return IPPMessage.response(
                version: .v2_0,
                status: .serverErrorVersionNotSupported,
                requestID: request.requestID,
                statusMessage: "IPP version \(request.version) not supported"
            )
        }
        let replyVersion: IPPVersion = (request.version.major == 1) ? .v1_1 : .v2_0

        // Validate attributes-charset (RFC 8011 §3.1.4.1): accept utf-8 / us-ascii.
        if let charset = request.operationAttributes?.stringValue(for: "attributes-charset")?.lowercased(),
           charset != "utf-8", charset != "us-ascii" {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorCharsetNotSupported,
                requestID: request.requestID,
                statusMessage: "Unsupported charset '\(charset)'"
            )
        }

        guard let operation = request.operation else {
            return IPPMessage.response(
                version: replyVersion,
                status: .serverErrorOperationNotSupported,
                requestID: request.requestID,
                statusMessage: "Operation 0x\(String(request.code, radix: 16)) not supported"
            )
        }

        // Resolve target bridged printer from URL path `/printers/<slug>`, `printer-uri`, or default.
        guard let printer = resolveTargetPrinter(path: path, request: request) else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Target printer not found for path '\(path)'"
            )
        }

        let printerURI = "ipp://\(hostForURI)/\(printer.resourcePath)"

        switch operation {
        case .getPrinterAttributes:
            return await handleGetPrinterAttributes(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI,
                hostForURI: hostForURI
            )

        case .validateJob:
            return handleValidateJob(request: request, replyVersion: replyVersion)

        case .printJob:
            return await handlePrintJob(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI,
                remoteAddress: remoteAddress
            )

        case .createJob:
            return handleCreateJob(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI,
                remoteAddress: remoteAddress
            )

        case .sendDocument:
            return await handleSendDocument(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI
            )

        case .closeJob:
            return await handleCloseJob(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI
            )

        case .getJobs:
            return handleGetJobs(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI
            )

        case .getJobAttributes:
            return handleGetJobAttributes(
                request: request,
                replyVersion: replyVersion,
                printerURI: printerURI
            )

        case .cancelJob:
            return await handleCancelJob(
                request: request,
                replyVersion: replyVersion
            )

        case .cancelMyJobs:
            return await handleCancelMyJobs(
                request: request,
                replyVersion: replyVersion,
                printer: printer
            )

        case .identifyPrinter:
            logger.info("Identify-Printer requested for '\(printer.displayName)' (\(printer.appleTalkTarget))")
            return IPPMessage.response(version: replyVersion, status: .successfulOK, requestID: request.requestID)
        }
    }

    // MARK: - Get-Printer-Attributes (RFC 8011 §3.2.5 & PWG 5100.14 AirPrint)

    private func handleGetPrinterAttributes(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String,
        hostForURI: String
    ) async -> IPPMessage {
        let liveStatus: AirPrintLivePrinterStatus
        if let prober = probeStatus {
            liveStatus = await prober(printer)
        } else {
            let hasActive = jobs.values.contains { $0.printerSlug == printer.id && $0.state == .processing }
            liveStatus = hasActive
                ? AirPrintLivePrinterStatus(state: 4, reasons: ["none"], message: "Printing")
                : .idle
        }

        let queuedCount = Int32(jobs.values.filter { $0.printerSlug == printer.id && !$0.state.isTerminal }.count)
        let upTime = currentUpTimeSeconds()
        let adminURL = "http://\(hostForURI)/\(printer.resourcePath)"
        let makeAndModel = "Apple \(printer.printerType.displayName) (AfterTalk Bridge)"
        let location = printer.address.isEmpty
            ? "AppleTalk \(printer.appleTalkTarget)@\(printer.zone)"
            : "AppleTalk \(printer.address) (Zone \(printer.zone))"

        // PWG 5100.14 / AirPrint media-col (US Letter: 215.9mm x 279.4mm = 21590 x 27940 hundredths of mm;
        // 12pt margins = 423 hundredths of mm).
        let letterMediaCol = makeMediaCol(xDim: 21590, yDim: 27940, margin: 423, type: "stationery")
        let a4MediaCol = makeMediaCol(xDim: 21000, yDim: 29700, margin: 423, type: "stationery")
        let legalMediaCol = makeMediaCol(xDim: 21590, yDim: 35560, margin: 423, type: "stationery")

        let colorModesSupported: [IPPValue] = printer.colorSupported
            ? [.keyword("monochrome"), .keyword("color"), .keyword("auto")]
            : [.keyword("monochrome")]

        let pwgRasterTypes: [IPPValue] = printer.colorSupported
            ? [.keyword("sgray_8"), .keyword("srgb_8"), .keyword("black_1")]
            : [.keyword("sgray_8"), .keyword("black_1")]

        let urfValues: [IPPValue] = AirPrintAdvertisement
            .urfCapabilities(colorSupported: printer.colorSupported)
            .map { .keyword($0) }

        let supportedOps: [IPPValue] = IPPOperation.allCases.map { .enum(Int32($0.rawValue)) }
        let supportedFormats: [IPPValue] = (AirPrintAdvertisement.supportedPDLs + ["application/octet-stream"])
            .map { .mimeMediaType($0) }

        let allAttrs: [IPPAttribute] = [
            // Required RFC 8011 §4.4 printer description & status attributes
            IPPAttribute(name: "printer-uri-supported", value: .uri(printerURI)),
            IPPAttribute(name: "uri-authentication-supported", value: .keyword("none")),
            IPPAttribute(name: "uri-security-supported", value: .keyword("none")),
            IPPAttribute(name: "printer-name", value: .nameWithoutLanguage(printer.displayName)),
            IPPAttribute(name: "printer-info", value: .textWithoutLanguage(printer.displayName)),
            IPPAttribute(name: "printer-make-and-model", value: .textWithoutLanguage(makeAndModel)),
            IPPAttribute(name: "printer-location", value: .textWithoutLanguage(location)),
            IPPAttribute(name: "printer-more-info", value: .uri(adminURL)),
            IPPAttribute(name: "printer-uuid", value: .uri("urn:uuid:\(printer.deterministicUUID)")),
            IPPAttribute(name: "printer-state", value: .enum(liveStatus.state)),
            IPPAttribute(name: "printer-state-reasons", values: liveStatus.reasons.map { .keyword($0) }),
            IPPAttribute(name: "printer-state-message", value: .textWithoutLanguage(liveStatus.message)),
            IPPAttribute(name: "printer-is-accepting-jobs", value: .boolean(true)),
            IPPAttribute(name: "queued-job-count", value: .integer(queuedCount)),
            IPPAttribute(name: "pdl-override-supported", value: .keyword("attempted")),
            IPPAttribute(name: "printer-up-time", value: .integer(upTime)),
            IPPAttribute(name: "printer-config-change-time", value: .integer(1)),
            IPPAttribute(name: "printer-state-change-time", value: .integer(upTime)),

            // Protocol & operation capabilities
            IPPAttribute(name: "ipp-versions-supported", values: [.keyword("1.1"), .keyword("2.0")]),
            IPPAttribute(name: "ipp-features-supported", values: [.keyword("airprint-1.4"), .keyword("ipp-everywhere")]),
            IPPAttribute(name: "operations-supported", values: supportedOps),
            IPPAttribute(name: "charset-configured", value: .charset("utf-8")),
            IPPAttribute(name: "charset-supported", values: [.charset("utf-8"), .charset("us-ascii")]),
            IPPAttribute(name: "natural-language-configured", value: .naturalLanguage("en")),
            IPPAttribute(name: "generated-natural-language-supported", value: .naturalLanguage("en")),
            IPPAttribute(name: "document-format-default", value: .mimeMediaType("application/pdf")),
            IPPAttribute(name: "document-format-supported", values: supportedFormats),
            IPPAttribute(name: "compression-supported", value: .keyword("none")),
            IPPAttribute(name: "multiple-document-jobs-supported", value: .boolean(false)),
            IPPAttribute(name: "multiple-document-handling-default", value: .keyword("single-document")),
            IPPAttribute(name: "multiple-document-handling-supported", value: .keyword("single-document")),

            // Color, sides, copies, orientation, quality
            IPPAttribute(name: "color-supported", value: .boolean(printer.colorSupported)),
            IPPAttribute(name: "print-color-mode-default", value: .keyword(printer.colorSupported ? "auto" : "monochrome")),
            IPPAttribute(name: "print-color-mode-supported", values: colorModesSupported),
            IPPAttribute(name: "sides-default", value: .keyword("one-sided")),
            IPPAttribute(name: "sides-supported", value: .keyword("one-sided")),
            IPPAttribute(name: "copies-default", value: .integer(1)),
            IPPAttribute(name: "copies-supported", value: .rangeOfInteger(lower: 1, upper: 99)),
            IPPAttribute(name: "orientation-requested-default", value: .enum(3)),
            IPPAttribute(name: "orientation-requested-supported", values: [.enum(3), .enum(4)]),
            IPPAttribute(name: "print-quality-default", value: .enum(4)),
            IPPAttribute(name: "print-quality-supported", values: [.enum(3), .enum(4), .enum(5)]),
            IPPAttribute(name: "finishings-default", value: .enum(3)),
            IPPAttribute(name: "finishings-supported", value: .enum(3)),

            // Media & PWG 5100.14 media-col collections required by iOS AirPrint & macOS IPP Everywhere
            IPPAttribute(name: "media-default", value: .keyword("na_letter_8.5x11in")),
            IPPAttribute(name: "media-ready", value: .keyword("na_letter_8.5x11in")),
            IPPAttribute(name: "media-supported", values: [
                .keyword("na_letter_8.5x11in"),
                .keyword("iso_a4_210x297mm"),
                .keyword("na_legal_8.5x14in"),
            ]),
            IPPAttribute(name: "media-type-supported", value: .keyword("stationery")),
            IPPAttribute(name: "media-bottom-margin-supported", value: .integer(423)),
            IPPAttribute(name: "media-left-margin-supported", value: .integer(423)),
            IPPAttribute(name: "media-right-margin-supported", value: .integer(423)),
            IPPAttribute(name: "media-top-margin-supported", value: .integer(423)),
            IPPAttribute(name: "media-col-default", value: letterMediaCol),
            IPPAttribute(name: "media-col-ready", value: letterMediaCol),
            IPPAttribute(name: "media-col-database", values: [letterMediaCol, a4MediaCol, legalMediaCol]),
            IPPAttribute(name: "media-col-supported", values: [
                .keyword("media-size"),
                .keyword("media-bottom-margin"),
                .keyword("media-left-margin"),
                .keyword("media-right-margin"),
                .keyword("media-top-margin"),
                .keyword("media-type"),
            ]),

            // Apple URF & PWG-Raster driverless printing capabilities (PWG 5100.14 / PWG 5102.4)
            IPPAttribute(name: "urf-supported", values: urfValues),
            IPPAttribute(name: "pwg-raster-document-resolution-supported", value: .resolution(IPPResolution(crossFeed: 300, feed: 300))),
            IPPAttribute(name: "pwg-raster-document-type-supported", values: pwgRasterTypes),
            IPPAttribute(name: "pwg-raster-document-sheet-back", value: .keyword("normal")),
            IPPAttribute(name: "printer-resolution-default", value: .resolution(IPPResolution(crossFeed: 300, feed: 300))),
            IPPAttribute(name: "printer-resolution-supported", values: [
                .resolution(IPPResolution(crossFeed: 150, feed: 150)),
                .resolution(IPPResolution(crossFeed: 300, feed: 300)),
            ]),
            IPPAttribute(name: "pdf-versions-supported", values: [
                .keyword("adobe-1.4"),
                .keyword("adobe-1.5"),
                .keyword("adobe-1.6"),
                .keyword("adobe-1.7"),
            ]),
        ]

        // Filter by `requested-attributes` when explicitly requested (RFC 8011 §3.2.5.1).
        let requested = Set(request.operationAttributes?.stringValues(for: "requested-attributes") ?? [])
        let filtered: [IPPAttribute]
        if requested.isEmpty || requested.contains("all") {
            filtered = allAttrs
        } else {
            filtered = allAttrs.filter { attr in
                if requested.contains(attr.name) { return true }
                if requested.contains("printer-description") || requested.contains("job-template") { return true }
                return false
            }
        }

        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [IPPAttributeGroup(tag: .printerAttributes, attributes: filtered)]
        )
    }

    // MARK: - Validate-Job (RFC 8011 §3.2.3)

    private func handleValidateJob(request: IPPMessage, replyVersion: IPPVersion) -> IPPMessage {
        if let compression = request.operationAttributes?.stringValue(for: "compression")?.lowercased(),
           compression != "none" {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorCompressionNotSupported,
                requestID: request.requestID,
                statusMessage: "Compression '\(compression)' is not supported"
            )
        }
        if let mime = request.operationAttributes?.stringValue(for: "document-format")?.lowercased(),
           !isSupportedMime(mime) {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorDocumentFormatNotSupported,
                requestID: request.requestID,
                statusMessage: "Document format '\(mime)' is not supported"
            )
        }
        return IPPMessage.response(version: replyVersion, status: .successfulOK, requestID: request.requestID)
    }

    // MARK: - Print-Job (RFC 8011 §3.2.1)

    private func handlePrintJob(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String,
        remoteAddress: String
    ) async -> IPPMessage {
        let validation = handleValidateJob(request: request, replyVersion: replyVersion)
        if validation.statusCode != .successfulOK {
            return validation
        }

        let jobID = allocateJobID()
        let declaredFormat = request.operationAttributes?.stringValue(for: "document-format")
        let detectedFormat = AirPrintDocumentFormat.detect(declaredMimeType: declaredFormat, data: request.data)
        let jobName = request.operationAttributes?.stringValue(for: "job-name") ?? "AirPrint Job \(jobID)"
        let userName = request.operationAttributes?.stringValue(for: "requesting-user-name") ?? remoteAddress
        let colorRequested = resolveColorRequest(request: request, printer: printer)
        let copies = max(1, min(99, Int(request.jobAttributes?.intValue(for: "copies") ?? 1)))

        let tracked = IPPTrackedJob(
            jobID: jobID,
            recordID: UUID(),
            printerSlug: printer.id,
            printerName: printer.displayName,
            printerType: printer.printerType,
            jobName: jobName,
            requestingUser: userName,
            remoteAddress: remoteAddress,
            documentFormat: declaredFormat ?? detectedFormat.rawValue,
            colorRequested: colorRequested,
            copies: copies,
            documentData: request.data,
            state: .processing,
            stateReason: IPPJobState.processing.defaultReason,
            createdUpTime: currentUpTimeSeconds(),
            processingUpTime: currentUpTimeSeconds(),
            completedUpTime: nil,
            impressionsCompleted: 0,
            forwardedBytes: 0,
            detail: "Rendering \(detectedFormat.rawValue) for \(printer.displayName)...",
            createdAt: Date(),
            deliveryTask: nil
        )
        jobs[jobID] = tracked
        await emitEvent(for: tracked)
        scheduleDelivery(jobID: jobID, printer: printer)

        let jobGroup = makeJobAttributesGroup(for: tracked, printerURI: printerURI, summaryOnly: true)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [jobGroup]
        )
    }

    // MARK: - Create-Job (RFC 8011 §3.2.4) & Send-Document (RFC 8011 §3.3.1)

    private func handleCreateJob(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String,
        remoteAddress: String
    ) -> IPPMessage {
        let jobID = allocateJobID()
        let jobName = request.operationAttributes?.stringValue(for: "job-name") ?? "AirPrint Job \(jobID)"
        let userName = request.operationAttributes?.stringValue(for: "requesting-user-name") ?? remoteAddress
        let colorRequested = resolveColorRequest(request: request, printer: printer)
        let copies = max(1, min(99, Int(request.jobAttributes?.intValue(for: "copies") ?? 1)))

        let tracked = IPPTrackedJob(
            jobID: jobID,
            recordID: UUID(),
            printerSlug: printer.id,
            printerName: printer.displayName,
            printerType: printer.printerType,
            jobName: jobName,
            requestingUser: userName,
            remoteAddress: remoteAddress,
            documentFormat: "application/octet-stream",
            colorRequested: colorRequested,
            copies: copies,
            documentData: Data(),
            state: .pendingHeld,
            stateReason: "job-incoming",
            createdUpTime: currentUpTimeSeconds(),
            processingUpTime: nil,
            completedUpTime: nil,
            impressionsCompleted: 0,
            forwardedBytes: 0,
            detail: "Waiting for Send-Document...",
            createdAt: Date(),
            deliveryTask: nil
        )
        jobs[jobID] = tracked

        let jobGroup = makeJobAttributesGroup(for: tracked, printerURI: printerURI, summaryOnly: true)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [jobGroup]
        )
    }

    private func handleSendDocument(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String
    ) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID] else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Job not found"
            )
        }
        guard !job.state.isTerminal else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotPossible,
                requestID: request.requestID,
                statusMessage: "Job \(jobID) is already in terminal state"
            )
        }

        if let declaredFormat = request.operationAttributes?.stringValue(for: "document-format") {
            if !isSupportedMime(declaredFormat.lowercased()) {
                return IPPMessage.response(
                    version: replyVersion,
                    status: .clientErrorDocumentFormatNotSupported,
                    requestID: request.requestID,
                    statusMessage: "Document format '\(declaredFormat)' is not supported"
                )
            }
            job.documentFormat = declaredFormat
        }
        if !request.data.isEmpty {
            job.documentData.append(request.data)
        }

        let lastDocument = request.operationAttributes?.boolValue(for: "last-document") ?? true
        if lastDocument {
            let detected = AirPrintDocumentFormat.detect(declaredMimeType: job.documentFormat, data: job.documentData)
            if job.documentFormat == "application/octet-stream" {
                job.documentFormat = detected.rawValue
            }
            job.state = .processing
            job.stateReason = IPPJobState.processing.defaultReason
            job.processingUpTime = currentUpTimeSeconds()
            job.detail = "Rendering \(detected.rawValue) for \(printer.displayName)..."
            jobs[jobID] = job
            await emitEvent(for: job)
            scheduleDelivery(jobID: jobID, printer: printer)
        } else {
            jobs[jobID] = job
        }

        let jobGroup = makeJobAttributesGroup(for: job, printerURI: printerURI, summaryOnly: true)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [jobGroup]
        )
    }

    private func handleCloseJob(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String
    ) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID] else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID
            )
        }
        if job.state == .pendingHeld {
            if job.documentData.isEmpty {
                job.state = .completed
                job.stateReason = IPPJobState.completed.defaultReason
                job.completedUpTime = currentUpTimeSeconds()
                job.detail = "Closed empty job"
                jobs[jobID] = job
            } else {
                job.state = .processing
                job.stateReason = IPPJobState.processing.defaultReason
                job.processingUpTime = currentUpTimeSeconds()
                jobs[jobID] = job
                await emitEvent(for: job)
                scheduleDelivery(jobID: jobID, printer: printer)
            }
        }
        let jobGroup = makeJobAttributesGroup(for: job, printerURI: printerURI, summaryOnly: true)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [jobGroup]
        )
    }

    // MARK: - Get-Jobs (RFC 8011 §3.2.6) & Get-Job-Attributes (RFC 8011 §3.3.4)

    private func handleGetJobs(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        printerURI: String
    ) -> IPPMessage {
        let which = request.operationAttributes?.stringValue(for: "which-jobs")?.lowercased() ?? "not-completed"
        let myJobs = request.operationAttributes?.boolValue(for: "my-jobs") ?? false
        let reqUser = request.operationAttributes?.stringValue(for: "requesting-user-name")
        let limit = request.operationAttributes?.intValue(for: "limit").map { max(1, Int($0)) }

        var matched = jobs.values.filter { job in
            guard job.printerSlug == printer.id else { return false }
            if myJobs, let reqUser, job.requestingUser != reqUser { return false }
            switch which {
            case "completed": return job.state.isTerminal
            case "all": return true
            default: return !job.state.isTerminal // "not-completed"
            }
        }.sorted { $0.jobID < $1.jobID }

        if let limit, matched.count > limit {
            matched = Array(matched.prefix(limit))
        }

        let groups = matched.map { makeJobAttributesGroup(for: $0, printerURI: printerURI, summaryOnly: false) }
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: groups
        )
    }

    private func handleGetJobAttributes(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printerURI: String
    ) -> IPPMessage {
        guard let jobID = resolveJobID(from: request), let job = jobs[jobID] else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Job not found"
            )
        }
        let group = makeJobAttributesGroup(for: job, printerURI: printerURI, summaryOnly: false)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [group]
        )
    }

    // MARK: - Cancel-Job (RFC 8011 §3.3.3) & Cancel-My-Jobs (PWG 5100.11 §3.2)

    private func handleCancelJob(request: IPPMessage, replyVersion: IPPVersion) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID] else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Job not found"
            )
        }
        guard !job.state.isTerminal else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotPossible,
                requestID: request.requestID,
                statusMessage: "Job \(jobID) cannot be canceled in state \(job.state.rawValue)"
            )
        }
        job.deliveryTask?.cancel()
        job.deliveryTask = nil
        job.state = .canceled
        job.stateReason = IPPJobState.canceled.defaultReason
        job.completedUpTime = currentUpTimeSeconds()
        job.detail = "Canceled by client"
        jobs[jobID] = job
        await emitEvent(for: job)
        return IPPMessage.response(version: replyVersion, status: .successfulOK, requestID: request.requestID)
    }

    private func handleCancelMyJobs(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig
    ) async -> IPPMessage {
        let reqUser = request.operationAttributes?.stringValue(for: "requesting-user-name")
        var canceledAny = false
        for (id, var job) in jobs where job.printerSlug == printer.id && !job.state.isTerminal {
            if let reqUser, !reqUser.isEmpty, job.requestingUser != reqUser {
                continue
            }
            job.deliveryTask?.cancel()
            job.deliveryTask = nil
            job.state = .canceled
            job.stateReason = IPPJobState.canceled.defaultReason
            job.completedUpTime = currentUpTimeSeconds()
            job.detail = "Canceled by user"
            jobs[id] = job
            await emitEvent(for: job)
            canceledAny = true
        }
        let status: IPPStatusCode = canceledAny ? .successfulOK : .clientErrorNotFound
        return IPPMessage.response(version: replyVersion, status: status, requestID: request.requestID)
    }

    // MARK: - Async Job Delivery Execution

    private func scheduleDelivery(jobID: Int32, printer: AirPrintBridgedPrinterConfig) {
        guard let job = jobs[jobID] else { return }
        let submitted = AirPrintSubmittedJob(
            jobID: job.jobID,
            recordID: job.recordID,
            printer: printer,
            jobName: job.jobName,
            requestingUser: job.requestingUser,
            remoteAddress: job.remoteAddress,
            documentFormat: job.documentFormat,
            colorRequested: job.colorRequested,
            copies: job.copies,
            documentData: job.documentData
        )
        let deliver = self.deliverJob

        let task = Task<Void, Never> {
            do {
                let result = try await deliver(submitted)
                guard !Task.isCancelled else { return }
                await self.markJobCompleted(jobID: jobID, forwardedBytes: result.forwardedBytes, detail: result.detail)
            } catch is CancellationError {
                // Already transitioned to `.canceled` by Cancel-Job / stop().
            } catch {
                await self.markJobAborted(jobID: jobID, errorDescription: error.localizedDescription)
            }
        }
        jobs[jobID]?.deliveryTask = task
    }

    private func markJobCompleted(jobID: Int32, forwardedBytes: Int, detail: String) async {
        guard var job = jobs[jobID], !job.state.isTerminal else { return }
        job.deliveryTask = nil
        job.state = .completed
        job.stateReason = IPPJobState.completed.defaultReason
        job.completedUpTime = currentUpTimeSeconds()
        job.impressionsCompleted = 1
        job.forwardedBytes = forwardedBytes
        job.detail = detail
        jobs[jobID] = job
        await emitEvent(for: job)
    }

    private func markJobAborted(jobID: Int32, errorDescription: String) async {
        guard var job = jobs[jobID], !job.state.isTerminal else { return }
        job.deliveryTask = nil
        job.state = .aborted
        job.stateReason = IPPJobState.aborted.defaultReason
        job.completedUpTime = currentUpTimeSeconds()
        job.detail = errorDescription
        jobs[jobID] = job
        await emitEvent(for: job)
    }

    // MARK: - Helper Builders

    private func allocateJobID() -> Int32 {
        let id = nextJobID
        nextJobID += 1
        return id
    }

    private func currentUpTimeSeconds() -> Int32 {
        Int32(max(1, Int(Date().timeIntervalSince(startDate))))
    }

    private func makeEvent(for job: IPPTrackedJob) -> AirPrintJobEvent {
        AirPrintJobEvent(
            jobID: job.jobID,
            recordID: job.recordID,
            printerSlug: job.printerSlug,
            printerName: job.printerName,
            printerType: job.printerType,
            jobName: job.jobName,
            requestingUser: job.requestingUser,
            remoteAddress: job.remoteAddress,
            documentFormat: job.documentFormat,
            incomingBytes: job.documentData.count,
            forwardedBytes: job.forwardedBytes,
            state: job.state,
            detail: job.detail,
            timestamp: job.createdAt
        )
    }

    private func emitEvent(for job: IPPTrackedJob) async {
        if let cb = onJobEvent {
            await cb(makeEvent(for: job))
        }
    }

    private func makeJobAttributesGroup(
        for job: IPPTrackedJob,
        printerURI: String,
        summaryOnly: Bool
    ) -> IPPAttributeGroup {
        let jobURI = "\(printerURI)/jobs/\(job.jobID)"
        var attrs: [IPPAttribute] = [
            IPPAttribute(name: "job-uri", value: .uri(jobURI)),
            IPPAttribute(name: "job-id", value: .integer(job.jobID)),
            IPPAttribute(name: "job-state", value: .enum(job.state.rawValue)),
            IPPAttribute(name: "job-state-reasons", value: .keyword(job.stateReason)),
        ]
        if !summaryOnly {
            let kOctets = Int32(max(1, (job.documentData.count + 1023) / 1024))
            attrs.append(contentsOf: [
                IPPAttribute(name: "job-printer-uri", value: .uri(printerURI)),
                IPPAttribute(name: "job-printer-up-time", value: .integer(currentUpTimeSeconds())),
                IPPAttribute(name: "job-name", value: .nameWithoutLanguage(job.jobName)),
                IPPAttribute(name: "job-originating-user-name", value: .nameWithoutLanguage(job.requestingUser)),
                IPPAttribute(name: "job-k-octets", value: .integer(kOctets)),
                IPPAttribute(name: "job-impressions-completed", value: .integer(job.impressionsCompleted)),
                IPPAttribute(name: "time-at-creation", value: .integer(job.createdUpTime)),
            ])
            if let proc = job.processingUpTime {
                attrs.append(IPPAttribute(name: "time-at-processing", value: .integer(proc)))
            }
            if let comp = job.completedUpTime {
                attrs.append(IPPAttribute(name: "time-at-completed", value: .integer(comp)))
            }
        }
        return IPPAttributeGroup(tag: .jobAttributes, attributes: attrs)
    }

    private func makeMediaCol(xDim: Int32, yDim: Int32, margin: Int32, type: String) -> IPPValue {
        .collection([
            IPPAttribute(
                name: "media-size",
                value: .collection([
                    IPPAttribute(name: "x-dimension", value: .integer(xDim)),
                    IPPAttribute(name: "y-dimension", value: .integer(yDim)),
                ])
            ),
            IPPAttribute(name: "media-bottom-margin", value: .integer(margin)),
            IPPAttribute(name: "media-left-margin", value: .integer(margin)),
            IPPAttribute(name: "media-right-margin", value: .integer(margin)),
            IPPAttribute(name: "media-top-margin", value: .integer(margin)),
            IPPAttribute(name: "media-type", value: .keyword(type)),
        ])
    }

    private func isSupportedMime(_ mime: String) -> Bool {
        let base = mime.split(separator: ";").first.map(String.init) ?? mime
        let allowed: Set<String> = [
            "application/pdf",
            "image/urf",
            "image/pwg-raster",
            "application/postscript",
            "text/plain",
            "image/png",
            "image/jpeg",
            "application/octet-stream",
        ]
        return allowed.contains(base)
    }

    private func resolveColorRequest(request: IPPMessage, printer: AirPrintBridgedPrinterConfig) -> Bool {
        guard printer.colorSupported else { return false }
        if let mode = request.jobAttributes?.stringValue(for: "print-color-mode")?.lowercased() {
            if mode == "monochrome" { return false }
            if mode == "color" || mode == "auto" { return true }
        }
        return true
    }

    private func resolveTargetPrinter(path: String, request: IPPMessage) -> AirPrintBridgedPrinterConfig? {
        // 1. Check `/printers/<slug>` (or `/printers/<slug>/...`) in HTTP request path.
        if let slug = extractPrinterSlug(from: path), let match = printersBySlug[slug] {
            return match
        }
        // 2. Check `printer-uri` or `job-uri` attribute inside operation-attributes.
        if let uri = request.operationAttributes?.stringValue(for: "printer-uri")
            ?? request.operationAttributes?.stringValue(for: "job-uri"),
           let slug = extractPrinterSlug(from: extractPath(from: uri)),
           let match = printersBySlug[slug] {
            return match
        }
        // 3. Default `/` or `/ipp` or `/ipp/print` routes to the first active printer.
        if path == "/" || path == "/ipp" || path == "/ipp/print" || path == "/printers" || path == "/printers/" {
            return orderedPrinters.first
        }
        return nil
    }

    private func resolveJobID(from request: IPPMessage) -> Int32? {
        if let explicitID = request.operationAttributes?.intValue(for: "job-id") {
            return explicitID
        }
        if let jobURI = request.operationAttributes?.stringValue(for: "job-uri") {
            let path = extractPath(from: jobURI)
            let segments = path.split(separator: "/")
            if let last = segments.last, let parsed = Int32(last) {
                return parsed
            }
        }
        return nil
    }

    private func extractPath(from uri: String) -> String {
        // Strip scheme://authority if present (e.g., `ipp://host:8631/printers/lw` -> `/printers/lw`),
        // plus query string `?` or fragment `#` without regexes.
        var working = uri
        if let schemeRange = working.range(of: "://") {
            let afterScheme = working[schemeRange.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                working = String(afterScheme[slashIdx...])
            } else {
                working = "/"
            }
        }
        if let qIdx = working.firstIndex(of: "?") {
            working = String(working[..<qIdx])
        }
        if let hIdx = working.firstIndex(of: "#") {
            working = String(working[..<hIdx])
        }
        return working.isEmpty ? "/" : working
    }

    private func extractPrinterSlug(from path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2 && parts[0].lowercased() == "printers" {
            return String(parts[1])
        }
        return nil
    }

    private func resolveHostForURI(hostHeader: String?) -> String {
        if let header = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
            return header
        }
        let ip = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
        return "\(ip):\(_boundPort)"
    }

    private func buildAdminHTML(path: String, host: String) -> String {
        let targetSlug = extractPrinterSlug(from: path)
        let shown: [AirPrintBridgedPrinterConfig]
        if let targetSlug, let one = printersBySlug[targetSlug] {
            shown = [one]
        } else {
            shown = orderedPrinters
        }

        var rows = ""
        for p in shown {
            let escapedName = escapeHTML(p.displayName)
            let escapedType = escapeHTML(p.printerType.displayName)
            let escapedTarget = escapeHTML(p.address.isEmpty ? p.appleTalkTarget : "\(p.appleTalkTarget) (\(p.address))")
            let ippURL = escapeHTML("ipp://\(host)/\(p.resourcePath)")
            rows += "<li><strong>\(escapedName)</strong> (\(escapedType)) &mdash; AppleTalk: <code>\(escapedTarget)</code> &mdash; IPP: <code>\(ippURL)</code></li>\n"
        }

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><title>AfterTalk AirPrint Bridge</title></head>
        <body>
        <h1>AfterTalk AirPrint / IPP 2.0 Bridge</h1>
        <p>Bridged AppleTalk printers (\(shown.count)):</p>
        <ul>
        \(rows)</ul>
        <p>Total IPP jobs processed: \(jobs.count)</p>
        </body>
        </html>
        """
    }

    private func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }
}

// MARK: - SwiftNIO HTTP/1.1 Channel Handler

/// Per-connection SwiftNIO `NIOHTTP1` channel handler collecting HTTP request heads & bodies
/// (including `Expect: 100-continue` negotiation per RFC 8010 §4) and dispatching complete
/// requests into ``AirPrintIPPServer``.
private final class AirPrintHTTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let server: AirPrintIPPServer
    private let maxBodyBytes: Int

    private var currentHead: HTTPRequestHead?
    private var bodyBuffer = Data()
    private var bodyExceededLimit = false

    init(server: AirPrintIPPServer, maxBodyBytes: Int) {
        self.server = server
        self.maxBodyBytes = maxBodyBytes
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            currentHead = head
            bodyBuffer.removeAll(keepingCapacity: true)
            bodyExceededLimit = false

            // RFC 9110 §10.1.1 / RFC 8010 §4: iOS AirPrint and macOS CUPS send `Expect: 100-continue`
            // before streaming IPP job bodies; respond immediately with `100 Continue`.
            let expectValues = head.headers[canonicalForm: "expect"]
            if expectValues.contains(where: { $0.lowercased() == "100-continue" }) {
                let contHead = HTTPResponseHead(version: head.version, status: .continue)
                context.writeAndFlush(wrapOutboundOut(.head(contHead)), promise: nil)
            }

        case .body(var chunk):
            guard !bodyExceededLimit else { return }
            let readable = chunk.readableBytes
            if bodyBuffer.count + readable > maxBodyBytes {
                bodyExceededLimit = true
                bodyBuffer.removeAll(keepingCapacity: false)
                return
            }
            if let bytes = chunk.readBytes(length: readable) {
                bodyBuffer.append(contentsOf: bytes)
            }

        case .end:
            guard let head = currentHead else { return }
            let body = bodyBuffer
            let tooLarge = bodyExceededLimit
            currentHead = nil
            bodyBuffer.removeAll(keepingCapacity: false)
            bodyExceededLimit = false

            let keepAlive = head.isKeepAlive
            let httpVersion = head.version
            let hostHeader = head.headers.first(name: "Host")
            let remoteAddr = context.channel.remoteAddress?.ipAddress ?? "unknown"
            let channel = context.channel
            let srv = self.server

            if tooLarge {
                let errResp = IPPMessage.response(
                    version: .v2_0,
                    status: .clientErrorRequestEntityTooLarge,
                    requestID: 1,
                    statusMessage: "IPP request exceeds maximum body size"
                )
                Self.writeResponse(
                    on: channel,
                    version: httpVersion,
                    status: .payloadTooLarge,
                    contentType: "application/ipp",
                    body: errResp.encode(),
                    keepAlive: false
                )
                return
            }

            Task {
                let result = await srv.handleHTTPRequest(
                    method: head.method,
                    uri: head.uri,
                    hostHeader: hostHeader,
                    remoteAddress: remoteAddr,
                    body: body
                )
                Self.writeResponse(
                    on: channel,
                    version: httpVersion,
                    status: result.status,
                    contentType: result.contentType,
                    body: result.body,
                    keepAlive: keepAlive
                )
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    private static func writeResponse(
        on channel: any Channel,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        contentType: String,
        body: Data,
        keepAlive: Bool
    ) {
        channel.eventLoop.execute {
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: contentType)
            headers.add(name: "Content-Length", value: "\(body.count)")
            headers.add(name: "Server", value: "AfterTalk-AirPrint/2.0")
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")

            let respHead = HTTPResponseHead(version: version, status: status, headers: headers)
            channel.write(HTTPServerResponsePart.head(respHead), promise: nil)

            if !body.isEmpty {
                var buf = channel.allocator.buffer(capacity: body.count)
                buf.writeBytes(body)
                channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
            }

            let writeFuture = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
            if !keepAlive {
                writeFuture.whenComplete { _ in
                    channel.close(promise: nil)
                }
            }
        }
    }
}
#endif
