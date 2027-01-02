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
import PAPProtocol
import Synchronization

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
/// Returns the forwarded wire byte count, the number of pages of all copies (`nil` if it isn't known), and a concise
/// completion detail string.
public typealias AirPrintJobDeliverer = @Sendable (AirPrintSubmittedJob) async throws -> (
    forwardedBytes: Int, pages: Int?, detail: String
)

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
    /// Received document bytes, emptied when the job reaches a terminal state.
    var documentData: Data {
        didSet { documentByteCount = max(documentByteCount, documentData.count) }
    }
    /// Size of the received document, kept after `documentData` is released.
    private(set) var documentByteCount: Int
    var state: IPPJobState
    var stateReason: String
    var createdUpTime: Int32
    var processingUpTime: Int32?
    var completedUpTime: Int32?
    /// When the job ended, to sort jobs that ended in the same second.
    var endedAt: ContinuousClock.Instant?
    /// Pages printed, `nil` when that isn't known.
    var impressionsCompleted: Int32?
    var forwardedBytes: Int
    var detail: String
    var createdAt: Date
    var deliveryTask: Task<Void, Never>?
    /// Aborts a `.pendingHeld` job whose client stopped sending documents.
    var holdTimeoutTask: Task<Void, Never>?

    /// Enter a terminal state (RFC 8011 §5.3.7) and release the document, which is no longer
    /// needed: only the job's attributes stay available to clients.
    mutating func finish(_ newState: IPPJobState, upTime: Int32) {
        state = newState
        stateReason = newState.defaultReason
        completedUpTime = upTime
        endedAt = .now
        documentData = Data()
        holdTimeoutTask?.cancel()
        holdTimeoutTask = nil
    }

    /// Create a job record for a Print-Job or Create-Job request.
    init(
        jobID: Int32,
        printer: AirPrintBridgedPrinterConfig,
        jobName: String,
        requestingUser: String,
        remoteAddress: String,
        documentFormat: String,
        colorRequested: Bool,
        copies: Int,
        documentData: Data,
        state: IPPJobState,
        createdUpTime: Int32,
        detail: String
    ) {
        self.jobID = jobID
        self.recordID = UUID()
        self.printerSlug = printer.id
        self.printerName = printer.displayName
        self.printerType = printer.printerType
        self.jobName = jobName
        self.requestingUser = requestingUser
        self.remoteAddress = remoteAddress
        self.documentFormat = documentFormat
        self.colorRequested = colorRequested
        self.copies = copies
        self.documentData = documentData
        self.documentByteCount = documentData.count
        self.state = state
        self.stateReason = state.defaultReason
        self.createdUpTime = createdUpTime
        self.impressionsCompleted = 0
        self.forwardedBytes = 0
        self.detail = detail
        self.createdAt = Date()
    }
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
    /// Currently active (`.processing`) job ID per bridged printer slug so AppleTalk PAP
    /// deliveries are serialized one-at-a-time per printer (RFC 8011 §4.3.7).
    private var activeJobByPrinter: [String: Int32] = [:]
    /// Per-printer FIFO queue of `.pending` job IDs waiting for the active PAP job to complete.
    private var pendingQueueByPrinter: [String: [Int32]] = [:]
    /// Finished jobs kept for Get-Jobs, Get-Job-Attributes and status views.
    private static let maxFinishedJobs = 200
    /// Unfinished jobs accepted over all printers.
    private static let maxUnfinishedJobs = 100
    /// Seconds a held job may wait for its next Send-Document (RFC 8011 §5.4.31
    /// `multiple-operation-time-out`).
    private let multipleOperationTimeout: Int32
    /// Requests that are arriving or being handled.
    fileprivate nonisolated let uploads = AirPrintUploads()
    /// A document that takes longer than this no longer keeps its job from timing out.
    private static let longestUpload = Duration.seconds(3600)
    /// Total document bytes held for unfinished jobs.
    private let maxQueuedDocumentBytes: Int
    /// Timestamp of the most recent printer state transition (for `printer-state-change-date-time`).
    private var lastStateChangeDate = Date()

    /// Create an IPP 2.0 HTTP/1.1 server for `configuration`.
    ///
    /// - Parameter multipleOperationTimeout: Seconds before a job created with Create-Job is
    ///   aborted when no further Send-Document arrives.
    public init(
        configuration: AirPrintBridgeConfiguration,
        multipleOperationTimeout: Int32 = 60,
        deliverJob: @escaping AirPrintJobDeliverer,
        probeStatus: AirPrintStatusProber? = nil,
        onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.multipleOperationTimeout = max(1, multipleOperationTimeout)
        self.maxQueuedDocumentBytes = configuration.maxRequestBodyBytes * 8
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

    private var isStarting = false
    /// Set by ``finishAcceptedJobs()``: documents are refused from then on.
    private var isFinishing = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening for HTTP/1.1 IPP 2.0 requests and return the bound TCP port.
    public func start() async throws -> UInt16 {
        if serverChannel != nil {
            return _boundPort
        }
        guard !isStarting else {
            throw AirPrintServerError.bindFailed("AirPrint IPP server start already in progress")
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let maxBody = configuration.maxRequestBodyBytes
        // Bound what unauthenticated clients can hold: connections, and request bodies in transit.
        let budget = ServerResourceBudget(maxConnections: 64, maxBytes: maxBody * 8)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(
                    withPipeliningAssistance: true,
                    withErrorHandling: true
                ).flatMap {
                    channel.pipeline.addHandler(
                        AirPrintHTTPChannelHandler(server: self, maxBodyBytes: maxBody, budget: budget)
                    )
                }
            }
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: configuration.bindHost, port: Int(configuration.port)).get()
            guard lifecycleGeneration == gen else {
                try? await channel.close().get()
                try? await group.shutdownGracefully()
                throw CancellationError()
            }
            let actualPort = UInt16(channel.localAddress?.port ?? Int(configuration.port))
            self.eventLoopGroup = group
            self.serverChannel = channel
            self.isFinishing = false
            self._boundPort = actualPort
            logger.info("AirPrint IPP 2.0 server listening on \(configuration.bindHost):\(actualPort) (\(orderedPrinters.count) printer(s))")
            return actualPort
        } catch is CancellationError {
            try? await group.shutdownGracefully()
            throw CancellationError()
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

    /// Number of jobs accepted from clients that are being printed or wait for their printer.
    public var unprintedJobCount: Int {
        activeJobByPrinter.count + pendingQueueByPrinter.values.reduce(0) { $0 + $1.count }
    }

    /// Refuses new documents and returns once the accepted ones are printed or have failed.
    ///
    /// Clients got `successful-ok` for these jobs, which exist only in memory, so ``stop()`` would
    /// lose them. Clients can still ask for the state of their jobs meanwhile.
    public func finishAcceptedJobs() async {
        isFinishing = true
        while unprintedJobCount > 0, serverChannel != nil, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Gracefully stop the IPP server, cancel in-flight job deliveries, and release the TCP socket.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        activeJobByPrinter.removeAll()
        pendingQueueByPrinter.removeAll()
        for (id, var job) in jobs {
            job.deliveryTask?.cancel()
            job.deliveryTask = nil
            job.holdTimeoutTask?.cancel()
            job.holdTimeoutTask = nil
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
        contentType: String?,
        remoteAddress: String,
        body: Data
    ) async -> HTTPResponsePayload {
        // RFC 9110 §7.4: a request for a name that is not this server's is misdirected. Without this check, a web
        // page whose own name leads here would count as the same site to a browser (DNS rebinding).
        guard Self.isOwnHost(hostHeader, ownNames: [ProcessInfo.processInfo.hostName, configuration.bindHost]) else {
            return HTTPResponsePayload(
                status: .misdirectedRequest,
                contentType: "text/plain; charset=utf-8",
                body: Data("Use this computer's IP address or its .local name to reach the printers.".utf8)
            )
        }

        let cleanPath = extractPath(from: uri)
        let hostForURL = resolveHostForURI(hostHeader: hostHeader)

        if method == .GET || method == .HEAD {
            // Serve a minimal valid PNG icon for `printer-icons` URIs (PWG 5100.14 §5.2).
            if cleanPath.lowercased().hasSuffix("/icon.png") {
                let png = method == .HEAD ? Data() : Self.printerIconPNG
                return HTTPResponsePayload(status: .ok, contentType: "image/png", body: png)
            }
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

        // RFC 8010 §4 requires this type. It also keeps out web pages: a browser sends it to another site only
        // after asking that site, which this server never allows, while it sends `text/plain` without asking.
        let mediaType = (contentType ?? "").split(separator: ";").first.map(String.init) ?? ""
        guard mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "application/ipp" else {
            return HTTPResponsePayload(
                status: .unsupportedMediaType,
                contentType: "text/plain; charset=utf-8",
                body: Data("Unsupported content type. Use POST with application/ipp.".utf8)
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

        if let problem = Self.problem(with: request) {
            return IPPMessage.response(
                version: replyVersion,
                status: problem.status,
                requestID: request.requestID,
                statusMessage: problem.message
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

        // RFC 8011 §3.1.5 / §4.2: every request MUST include a target URI (`printer-uri` for printer
        // operations; `printer-uri` or `job-uri` for job operations).
        let hasPrinterURI = !(request.operationAttributes?.stringValue(for: "printer-uri")?.isEmpty ?? true)
        let hasJobURI = !(request.operationAttributes?.stringValue(for: "job-uri")?.isEmpty ?? true)
        let allowsJobURI: Bool = {
            switch operation {
            case .sendDocument, .getJobAttributes, .cancelJob, .closeJob: return true
            default: return false
            }
        }()
        if !hasPrinterURI && !(allowsJobURI && hasJobURI) {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorBadRequest,
                requestID: request.requestID,
                statusMessage: "Missing required 'printer-uri' operation attribute"
            )
        }

        // Resolve target bridged printer from URL path `/printers/<slug>`, `printer-uri`, or default.
        guard var printer = resolveTargetPrinter(path: path, request: request) else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Target printer not found for path '\(path)'"
            )
        }

        // A job stays on the printer it was created on, whatever address the client uses for it (RFC 8011 §4.3.1).
        if allowsJobURI, let jobID = resolveJobID(from: request), let job = jobs[jobID],
           let jobPrinter = configuration.printers.first(where: { $0.enabled && $0.id == job.printerSlug }) {
            printer = jobPrinter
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
                printerURI: printerURI,
                remoteAddress: remoteAddress
            )

        case .closeJob:
            return await handleCloseJob(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                printerURI: printerURI,
                remoteAddress: remoteAddress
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
                replyVersion: replyVersion,
                remoteAddress: remoteAddress
            )

        case .cancelMyJobs:
            return await handleCancelMyJobs(
                request: request,
                replyVersion: replyVersion,
                printer: printer,
                remoteAddress: remoteAddress
            )

        case .identifyPrinter:
            logger.info("Identify-Printer requested for '\(printer.displayName)' (\(printer.appleTalkTarget))")
            return IPPMessage.response(version: replyVersion, status: .successfulOK, requestID: request.requestID)
        }
    }

    /// What is wrong with a request before its operation is looked at, `nil` when nothing is.
    private static func problem(with request: IPPMessage) -> (status: IPPStatusCode, message: String)? {
        // RFC 8011 §3.1.1 / §4.1.1: `request-id` MUST be in `1...2^31-1`; `0` or negative is invalid.
        guard request.requestID > 0 else {
            return (.clientErrorBadRequest, "Invalid IPP request-id \(request.requestID) (must be >= 1)")
        }

        // RFC 8011 §3.1.4 / §4.1.4: first attribute group MUST be `operation-attributes-tag` (`0x01`),
        // beginning with `attributes-charset` first and `attributes-natural-language` second.
        guard let firstGroup = request.groups.first,
              firstGroup.tag == .operationAttributes,
              firstGroup.attributes.count >= 2,
              firstGroup.attributes[0].name == "attributes-charset",
              let charset = firstGroup.attributes[0].values.first?.stringValue?.lowercased(),
              !charset.isEmpty,
              firstGroup.attributes[1].name == "attributes-natural-language",
              let naturalLanguage = firstGroup.attributes[1].values.first?.stringValue,
              !naturalLanguage.isEmpty else {
            return (.clientErrorBadRequest, "Missing or misordered required operation attributes (attributes-charset, attributes-natural-language)")
        }

        // Validate attributes-charset (RFC 8011 §3.1.4.1): accept utf-8 / us-ascii.
        if charset != "utf-8" && charset != "us-ascii" {
            return (.clientErrorCharsetNotSupported, "Unsupported charset '\(charset)'")
        }
        return nil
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
        if activeJobByPrinter[printer.id] != nil {
            // Avoid contending with an active PAP transfer on the same AppleTalk printer/socket.
            liveStatus = AirPrintLivePrinterStatus(state: 4, reasons: ["none"], message: "Printing")
        } else if let prober = probeStatus {
            liveStatus = await prober(printer)
        } else {
            liveStatus = .idle
        }

        let attributes = descriptionAttributes(
            of: printer, liveStatus: liveStatus, printerURI: printerURI, hostForURI: hostForURI
        )
            + protocolAttributes()
            + jobOptionAttributes(of: printer)
            + mediaAttributes(of: printer)
            + rasterAttributes(of: printer)

        // Filter by `requested-attributes` when explicitly requested (RFC 8011 §3.2.5.1).
        let requested = Set(request.operationAttributes?.stringValues(for: "requested-attributes") ?? [])
        let filtered: [IPPAttribute]
        if requested.isEmpty || requested.contains("all") {
            filtered = attributes
        } else {
            filtered = attributes.filter { attr in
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

    /// Name, place, supplies and state of a printer (RFC 8011 §4.4 and PWG 5100.12 §6.2).
    private func descriptionAttributes(
        of printer: AirPrintBridgedPrinterConfig,
        liveStatus: AirPrintLivePrinterStatus,
        printerURI: String,
        hostForURI: String
    ) -> [IPPAttribute] {
        let queuedCount = Int32(jobs.values.filter { $0.printerSlug == printer.id && !$0.state.isTerminal }.count)
        let upTime = currentUpTimeSeconds()
        let adminURL = "http://\(hostForURI)/\(printer.resourcePath)"
        let iconURL = "http://\(hostForURI)/\(printer.resourcePath)/icon.png"
        let makeAndModel = "Apple \(printer.printerType.displayName) (AfterTalk Bridge)"
        let location = printer.address.isEmpty
            ? "AppleTalk \(printer.appleTalkTarget)@\(printer.zone)"
            : "AppleTalk \(printer.address) (Zone \(printer.zone))"

        let (supplyWire, supplyDesc): (String, String) = {
            switch printer.printerType {
            case .laserWriter, .laserWriter300:
                return ("type=toner;maxcapacity=100;level=100;colorantname=black;", "Black Toner")
            case .imageWriterII, .imageWriterLQ:
                return ("type=ribbon;maxcapacity=100;level=100;colorantname=black;", "Printer Ribbon")
            case .deskWriter, .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500:
                return ("type=inkCartridge;maxcapacity=100;level=100;colorantname=black;", "Black Ink")
            }
        }()
        // IEEE 1284 Device ID required by PWG 5100.14 §5.2 (`/^([-A-Za-z ]+:[^;]*;)+$/`).
        let cleanModel = printer.printerType.displayName.replacingOccurrences(of: ";", with: "")
        let deviceID = "MFG:Apple;MDL:\(cleanModel);CMD:POSTSCRIPT,URF,PWGRaster,PDF;"

        return [
            IPPAttribute(name: "printer-uri-supported", value: .uri(printerURI)),
            IPPAttribute(name: "uri-authentication-supported", value: .keyword("none")),
            IPPAttribute(name: "uri-security-supported", value: .keyword("none")),
            IPPAttribute(name: "printer-name", value: .nameWithoutLanguage(printer.displayName)),
            IPPAttribute(name: "printer-info", value: .textWithoutLanguage(printer.displayName)),
            IPPAttribute(name: "printer-make-and-model", value: .textWithoutLanguage(makeAndModel)),
            IPPAttribute(name: "printer-location", value: .textWithoutLanguage(location)),
            IPPAttribute(name: "printer-more-info", value: .uri(adminURL)),
            IPPAttribute(name: "printer-uuid", value: .uri("urn:uuid:\(printer.deterministicUUID)")),
            IPPAttribute(name: "printer-device-id", value: .textWithoutLanguage(deviceID)),
            IPPAttribute(name: "printer-geo-location", value: .unknown),
            IPPAttribute(name: "printer-icons", value: .uri(iconURL)),
            IPPAttribute(name: "printer-organization", value: .textWithoutLanguage("AfterTalk")),
            IPPAttribute(name: "printer-organizational-unit", value: .textWithoutLanguage("AppleTalk Bridge")),
            IPPAttribute(name: "printer-supply", value: .octetString(Data(supplyWire.utf8))),
            IPPAttribute(name: "printer-supply-description", value: .textWithoutLanguage(supplyDesc)),
            IPPAttribute(name: "printer-supply-info-uri", value: .uri(adminURL)),
            IPPAttribute(name: "printer-state", value: .enum(liveStatus.state)),
            IPPAttribute(name: "printer-state-reasons", values: liveStatus.reasons.map { .keyword($0) }),
            IPPAttribute(name: "printer-state-message", value: .textWithoutLanguage(liveStatus.message)),
            IPPAttribute(name: "printer-is-accepting-jobs", value: .boolean(true)),
            IPPAttribute(name: "queued-job-count", value: .integer(queuedCount)),
            IPPAttribute(name: "pdl-override-supported", value: .keyword("attempted")),
            IPPAttribute(name: "printer-up-time", value: .integer(upTime)),
            IPPAttribute(name: "printer-config-change-time", value: .integer(1)),
            IPPAttribute(name: "printer-config-change-date-time", value: .dateTime(makeIPPDateTime(from: startDate))),
            IPPAttribute(name: "printer-state-change-time", value: .integer(upTime)),
            IPPAttribute(name: "printer-state-change-date-time", value: .dateTime(makeIPPDateTime(from: lastStateChangeDate))),
            IPPAttribute(name: "pages-per-minute", value: .integer(Self.pagesPerMinute(of: printer))),
        ]
    }

    private static func pagesPerMinute(of printer: AirPrintBridgedPrinterConfig) -> Int32 {
        switch printer.printerType {
        case .laserWriter: return 8
        case .laserWriter300: return 4
        case .deskWriter, .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500: return 4
        case .imageWriterII, .imageWriterLQ: return 2
        }
    }

    /// The operations and formats of this server (RFC 8011, PWG 5100.12 and PWG 5100.14 §5.1–§5.2), the same for every printer.
    private func protocolAttributes() -> [IPPAttribute] {
        let supportedOps: [IPPValue] = IPPOperation.allCases.map { .enum(Int32($0.rawValue)) }
        let supportedFormats: [IPPValue] = (AirPrintAdvertisement.supportedPDLs + ["application/octet-stream"])
            .map { .mimeMediaType($0) }

        return [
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
            IPPAttribute(name: "multiple-operation-time-out", value: .integer(multipleOperationTimeout)),
            IPPAttribute(name: "multiple-operation-time-out-action", value: .keyword("abort-job")),
            IPPAttribute(name: "identify-actions-default", value: .keyword("display")),
            IPPAttribute(name: "identify-actions-supported", value: .keyword("display")),
            IPPAttribute(name: "job-ids-supported", value: .boolean(true)),
            IPPAttribute(name: "preferred-attributes-supported", value: .boolean(false)),
            IPPAttribute(name: "printer-get-attributes-supported", value: .keyword("document-format")),
            IPPAttribute(name: "which-jobs-supported", values: [.keyword("completed"), .keyword("not-completed"), .keyword("all")]),
            // Every page of a document is printed. A client that is told so sends only the pages it wants.
            IPPAttribute(name: "page-ranges-supported", value: .boolean(false)),
            IPPAttribute(name: "job-creation-attributes-supported", values: [
                .keyword("copies"),
                .keyword("finishings"),
                .keyword("media"),
                .keyword("media-col"),
                .keyword("multiple-document-handling"),
                .keyword("output-bin"),
                .keyword("print-color-mode"),
                .keyword("print-content-optimize"),
                .keyword("print-quality"),
                .keyword("print-rendering-intent"),
                .keyword("printer-resolution"),
                .keyword("sides"),
            ]),
        ]
    }

    /// Color, sides, copies, output bin, orientation, quality, optimization and rendering intent.
    private func jobOptionAttributes(of printer: AirPrintBridgedPrinterConfig) -> [IPPAttribute] {
        let colorModesSupported: [IPPValue] = printer.colorSupported
            ? [.keyword("monochrome"), .keyword("color"), .keyword("auto")]
            : [.keyword("monochrome")]

        return [
            IPPAttribute(name: "color-supported", value: .boolean(printer.colorSupported)),
            IPPAttribute(name: "print-color-mode-default", value: .keyword(printer.colorSupported ? "auto" : "monochrome")),
            IPPAttribute(name: "print-color-mode-supported", values: colorModesSupported),
            IPPAttribute(name: "print-content-optimize-default", value: .keyword("auto")),
            IPPAttribute(name: "print-content-optimize-supported", values: [
                .keyword("auto"),
                .keyword("graphic"),
                .keyword("photo"),
                .keyword("text"),
                .keyword("text-and-graphic"),
            ]),
            IPPAttribute(name: "print-rendering-intent-default", value: .keyword("auto")),
            IPPAttribute(name: "print-rendering-intent-supported", values: [
                .keyword("auto"),
                .keyword("perceptual"),
                .keyword("relative"),
            ]),
            IPPAttribute(name: "sides-default", value: .keyword("one-sided")),
            IPPAttribute(name: "sides-supported", value: .keyword("one-sided")),
            IPPAttribute(name: "output-bin-default", value: .keyword("face-down")),
            IPPAttribute(name: "output-bin-supported", value: .keyword("face-down")),
            IPPAttribute(name: "copies-default", value: .integer(1)),
            IPPAttribute(name: "copies-supported", value: .rangeOfInteger(lower: 1, upper: 99)),
            IPPAttribute(name: "orientation-requested-default", value: .enum(3)),
            IPPAttribute(name: "orientation-requested-supported", value: .enum(3)),
            IPPAttribute(name: "print-quality-default", value: .enum(4)),
            IPPAttribute(name: "print-quality-supported", values: [.enum(3), .enum(4), .enum(5)]),
            IPPAttribute(name: "finishings-default", value: .enum(3)),
            IPPAttribute(name: "finishings-supported", value: .enum(3)),
        ]
    }

    /// Paper sizes and margins, as the PWG 5100.14 collections that iOS and macOS need.
    private func mediaAttributes(of printer: AirPrintBridgedPrinterConfig) -> [IPPAttribute] {
        // PWG 5100.14 / AirPrint media-col & media-size-supported (US Letter: 215.9mm x 279.4mm =
        // 21590 x 27940 hundredths of mm).
        // StyleWriterPrintFile has the print record of US Letter only, with its own margins. Each is rounded up, so
        // that nothing inside them is cut off. The other printers have 12 points on every side.
        let sheetMargins = StyleWriterPrintFile.Model(printer.printerType)?.sheetMargins
        let letterOnly = sheetMargins != nil
        let margins: MediaMargins = sheetMargins.map {
            func hundredthsOfMM(_ points: Double) -> Int32 { Int32((points * 2540 / 72).rounded(.up)) }
            return (hundredthsOfMM($0.top), hundredthsOfMM($0.left), hundredthsOfMM($0.bottom), hundredthsOfMM($0.right))
        } ?? (423, 423, 423, 423)
        let letterSizeCol = makeMediaSizeCol(xDim: 21590, yDim: 27940)
        let a4SizeCol = makeMediaSizeCol(xDim: 21000, yDim: 29700)
        let legalSizeCol = makeMediaSizeCol(xDim: 21590, yDim: 35560)
        let letterMediaCol = makeMediaCol(xDim: 21590, yDim: 27940, margins: margins, type: "stationery")
        let a4MediaCol = makeMediaCol(xDim: 21000, yDim: 29700, margins: margins, type: "stationery")
        let legalMediaCol = makeMediaCol(xDim: 21590, yDim: 35560, margins: margins, type: "stationery")

        return [
            IPPAttribute(name: "media-default", value: .keyword("na_letter_8.5x11in")),
            IPPAttribute(name: "media-ready", value: .keyword("na_letter_8.5x11in")),
            IPPAttribute(name: "media-supported", values: [.keyword("na_letter_8.5x11in")] + (letterOnly ? [] : [
                .keyword("iso_a4_210x297mm"),
                .keyword("na_legal_8.5x14in"),
            ])),
            IPPAttribute(name: "media-size-supported", values: [letterSizeCol] + (letterOnly ? [] : [a4SizeCol, legalSizeCol])),
            IPPAttribute(name: "media-source-supported", values: [.keyword("auto"), .keyword("main")]),
            IPPAttribute(name: "media-type-supported", value: .keyword("stationery")),
            IPPAttribute(name: "media-bottom-margin-supported", value: .integer(margins.bottom)),
            IPPAttribute(name: "media-left-margin-supported", value: .integer(margins.left)),
            IPPAttribute(name: "media-right-margin-supported", value: .integer(margins.right)),
            IPPAttribute(name: "media-top-margin-supported", value: .integer(margins.top)),
            IPPAttribute(name: "media-col-default", value: letterMediaCol),
            IPPAttribute(name: "media-col-ready", value: letterMediaCol),
            IPPAttribute(name: "media-col-database", values: [letterMediaCol] + (letterOnly ? [] : [a4MediaCol, legalMediaCol])),
            IPPAttribute(name: "media-col-supported", values: [
                .keyword("media-size"),
                .keyword("media-bottom-margin"),
                .keyword("media-left-margin"),
                .keyword("media-right-margin"),
                .keyword("media-top-margin"),
                .keyword("media-type"),
            ]),
        ]
    }

    /// What Apple Raster, PWG Raster and PDF jobs may look like (PWG 5100.14 and PWG 5102.4).
    private func rasterAttributes(of printer: AirPrintBridgedPrinterConfig) -> [IPPAttribute] {
        let pwgRasterTypes: [IPPValue] = printer.colorSupported
            ? [.keyword("sgray_8"), .keyword("srgb_8"), .keyword("black_1")]
            : [.keyword("sgray_8"), .keyword("black_1")]

        let urfValues: [IPPValue] = AirPrintAdvertisement
            .urfCapabilities(colorSupported: printer.colorSupported)
            .map { .keyword($0) }

        var attributes = [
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
        // PWG 5100.12 §6.2: `pages-per-minute-color` MUST be included ONLY when `color-supported == true`.
        if printer.colorSupported {
            let pagesPerMinute = Self.pagesPerMinute(of: printer)
            attributes.append(IPPAttribute(name: "pages-per-minute-color", value: .integer(max(1, pagesPerMinute / 2))))
        }
        return attributes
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

        if let refusal = refuseNewDocument(byteCount: request.data.count, isNewJob: true, request: request, replyVersion: replyVersion) {
            return refusal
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
            printer: printer,
            jobName: jobName,
            requestingUser: userName,
            remoteAddress: remoteAddress,
            documentFormat: declaredFormat ?? detectedFormat.rawValue,
            colorRequested: colorRequested,
            copies: copies,
            documentData: request.data,
            state: .pending,
            createdUpTime: currentUpTimeSeconds(),
            detail: "Queued \(detectedFormat.rawValue) for \(printer.displayName)..."
        )
        jobs[jobID] = tracked
        await enqueueDelivery(jobID: jobID, printer: printer)

        let updated = jobs[jobID] ?? tracked
        let jobGroup = makeJobAttributesGroup(for: updated, printerURI: printerURI, summaryOnly: true)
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
        if let refusal = refuseNewDocument(byteCount: 0, isNewJob: true, request: request, replyVersion: replyVersion) {
            return refusal
        }
        let jobID = allocateJobID()
        let jobName = request.operationAttributes?.stringValue(for: "job-name") ?? "AirPrint Job \(jobID)"
        let userName = request.operationAttributes?.stringValue(for: "requesting-user-name") ?? remoteAddress
        let colorRequested = resolveColorRequest(request: request, printer: printer)
        let copies = max(1, min(99, Int(request.jobAttributes?.intValue(for: "copies") ?? 1)))

        let tracked = IPPTrackedJob(
            jobID: jobID,
            printer: printer,
            jobName: jobName,
            requestingUser: userName,
            remoteAddress: remoteAddress,
            documentFormat: "application/octet-stream",
            colorRequested: colorRequested,
            copies: copies,
            documentData: Data(),
            state: .pendingHeld,
            createdUpTime: currentUpTimeSeconds(),
            detail: "Waiting for Send-Document..."
        )
        jobs[jobID] = tracked
        restartHoldTimeout(jobID: jobID)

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
        printerURI: String,
        remoteAddress: String
    ) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID], job.printerSlug == printer.id else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Job not found"
            )
        }
        guard isOwner(of: job, request: request, remoteAddress: remoteAddress) else {
            return notAuthorized(request: request, replyVersion: replyVersion, jobID: jobID)
        }
        // RFC 8011 §3.3.1: a job accepts documents only until one arrived with `last-document`
        // (or Close-Job); afterwards the data would be accepted and then never printed.
        guard job.state == .pendingHeld else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotPossible,
                requestID: request.requestID,
                statusMessage: "Job \(jobID) does not accept further documents"
            )
        }

        // RFC 8011 §3.3.1.1: `last-document` (boolean) is a REQUIRED operation attribute on Send-Document.
        guard let lastDocument = request.operationAttributes?.boolValue(for: "last-document") else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorBadRequest,
                requestID: request.requestID,
                statusMessage: "Missing required 'last-document' operation attribute"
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
        guard job.documentData.count + request.data.count <= configuration.maxRequestBodyBytes else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorRequestEntityTooLarge,
                requestID: request.requestID,
                statusMessage: "Job \(jobID) exceeds the maximum document size"
            )
        }
        if let refusal = refuseNewDocument(byteCount: request.data.count, isNewJob: false, request: request, replyVersion: replyVersion) {
            return refusal
        }
        if !request.data.isEmpty {
            job.documentData.append(request.data)
        }

        if lastDocument {
            job.holdTimeoutTask?.cancel()
            job.holdTimeoutTask = nil
            let detected = AirPrintDocumentFormat.detect(declaredMimeType: job.documentFormat, data: job.documentData)
            if job.documentFormat == "application/octet-stream" {
                job.documentFormat = detected.rawValue
            }
            job.state = .pending
            job.stateReason = IPPJobState.pending.defaultReason
            job.detail = "Queued \(detected.rawValue) for \(printer.displayName)..."
            jobs[jobID] = job
            await enqueueDelivery(jobID: jobID, printer: printer)
        } else {
            jobs[jobID] = job
            restartHoldTimeout(jobID: jobID)
        }

        let updated = jobs[jobID] ?? job
        let jobGroup = makeJobAttributesGroup(for: updated, printerURI: printerURI, summaryOnly: true)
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
        printerURI: String,
        remoteAddress: String
    ) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID], job.printerSlug == printer.id else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID
            )
        }
        guard isOwner(of: job, request: request, remoteAddress: remoteAddress) else {
            return notAuthorized(request: request, replyVersion: replyVersion, jobID: jobID)
        }
        if job.state == .pendingHeld {
            if job.documentData.isEmpty {
                job.finish(.completed, upTime: currentUpTimeSeconds())
                job.detail = "Closed empty job"
                jobs[jobID] = job
            } else {
                job.holdTimeoutTask?.cancel()
                job.holdTimeoutTask = nil
                job.state = .pending
                job.stateReason = IPPJobState.pending.defaultReason
                jobs[jobID] = job
                await enqueueDelivery(jobID: jobID, printer: printer)
            }
        }
        let updated = jobs[jobID] ?? job
        let jobGroup = makeJobAttributesGroup(for: updated, printerURI: printerURI, summaryOnly: true)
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
        // RFC 8011 §4.2.6.2: completed jobs go from the newest to the oldest by the time of their completion, so that
        // a limit returns the latest.
        if which == "completed" {
            matched.sort { first, second in
                guard let firstEnd = first.endedAt, let secondEnd = second.endedAt else { return first.jobID > second.jobID }
                return firstEnd > secondEnd
            }
        }

        if let limit, matched.count > limit {
            matched = Array(matched.prefix(limit))
        }

        // RFC 8011 §3.2.6.1: when `requested-attributes` is omitted on `Get-Jobs`, the server
        // MUST return only `job-uri` and `job-id`.
        let requestedList = request.operationAttributes?.stringValues(for: "requested-attributes") ?? []
        let requestedFilter: Set<String>? = requestedList.isEmpty ? ["job-uri", "job-id"] : Set(requestedList)

        let groups = matched.map {
            makeJobAttributesGroup(for: $0, printerURI: printerURI, summaryOnly: false, requestedAttributes: requestedFilter)
        }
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
        let requestedList = request.operationAttributes?.stringValues(for: "requested-attributes") ?? []
        let requestedFilter: Set<String>? = requestedList.isEmpty ? nil : Set(requestedList)
        let group = makeJobAttributesGroup(for: job, printerURI: printerURI, summaryOnly: false, requestedAttributes: requestedFilter)
        return IPPMessage.response(
            version: replyVersion,
            status: .successfulOK,
            requestID: request.requestID,
            additionalGroups: [group]
        )
    }

    // MARK: - Cancel-Job (RFC 8011 §3.3.3) & Cancel-My-Jobs (PWG 5100.11 §3.2)

    private func handleCancelJob(
        request: IPPMessage,
        replyVersion: IPPVersion,
        remoteAddress: String
    ) async -> IPPMessage {
        guard let jobID = resolveJobID(from: request), var job = jobs[jobID] else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotFound,
                requestID: request.requestID,
                statusMessage: "Job not found"
            )
        }
        guard isOwner(of: job, request: request, remoteAddress: remoteAddress) else {
            return notAuthorized(request: request, replyVersion: replyVersion, jobID: jobID)
        }
        guard !job.state.isTerminal else {
            return IPPMessage.response(
                version: replyVersion,
                status: .clientErrorNotPossible,
                requestID: request.requestID,
                statusMessage: "Job \(jobID) cannot be canceled in state \(job.state.rawValue)"
            )
        }
        let printerSlug = job.printerSlug
        let wasActive = (activeJobByPrinter[printerSlug] == jobID)
        job.deliveryTask?.cancel()
        job.deliveryTask = nil
        job.finish(.canceled, upTime: currentUpTimeSeconds())
        job.detail = "Canceled by client"
        jobs[jobID] = job
        pendingQueueByPrinter[printerSlug]?.removeAll(where: { $0 == jobID })
        if wasActive {
            activeJobByPrinter.removeValue(forKey: printerSlug)
            lastStateChangeDate = Date()
        }
        await emitEvent(for: job)
        if wasActive {
            await pumpNextQueuedJob(for: printerSlug)
        }
        return IPPMessage.response(version: replyVersion, status: .successfulOK, requestID: request.requestID)
    }

    private func handleCancelMyJobs(
        request: IPPMessage,
        replyVersion: IPPVersion,
        printer: AirPrintBridgedPrinterConfig,
        remoteAddress: String
    ) async -> IPPMessage {
        var canceledJobs: [IPPTrackedJob] = []
        var canceledActive = false
        // Mutate all matching jobs synchronously before suspending at `emitEvent` so a snapshot
        // copy of `jobs` cannot clobber concurrent `.completed`/`.aborted` transitions across `await`.
        let matchingIDs = jobs.keys.filter { id in
            guard let job = jobs[id], job.printerSlug == printer.id, !job.state.isTerminal else {
                return false
            }
            return isOwner(of: job, request: request, remoteAddress: remoteAddress)
        }
        for id in matchingIDs {
            guard var job = jobs[id], !job.state.isTerminal else { continue }
            if activeJobByPrinter[printer.id] == id {
                activeJobByPrinter.removeValue(forKey: printer.id)
                canceledActive = true
            }
            pendingQueueByPrinter[printer.id]?.removeAll(where: { $0 == id })
            job.deliveryTask?.cancel()
            job.deliveryTask = nil
            job.finish(.canceled, upTime: currentUpTimeSeconds())
            job.detail = "Canceled by user"
            jobs[id] = job
            canceledJobs.append(job)
        }
        for job in canceledJobs {
            await emitEvent(for: job)
        }
        if canceledActive {
            lastStateChangeDate = Date()
            await pumpNextQueuedJob(for: printer.id)
        }
        let status: IPPStatusCode = !canceledJobs.isEmpty ? .successfulOK : .clientErrorNotFound
        return IPPMessage.response(version: replyVersion, status: status, requestID: request.requestID)
    }

    // MARK: - Per-Printer FIFO Job Queue & Async Delivery (RFC 8011 §4.3.7)

    /// Enqueue `jobID` for serialized FIFO delivery to `printer`.
    ///
    /// Classic AppleTalk PAP printers typically accept only one active PAP connection at a time
    /// (`maxConcurrentJobs = 1`) and share the bridge's DDP reply socket. Serializing delivery per
    /// target printer ensures concurrent AirPrint/IPP submissions transition cleanly through
    /// `pending` -> `processing` -> `completed` (RFC 8011 §4.3.7) without PAP busy/socket collisions.
    private func enqueueDelivery(jobID: Int32, printer: AirPrintBridgedPrinterConfig) async {
        if activeJobByPrinter[printer.id] == nil {
            await startActiveDelivery(jobID: jobID, printer: printer)
        } else {
            var queue = pendingQueueByPrinter[printer.id] ?? []
            queue.append(jobID)
            pendingQueueByPrinter[printer.id] = queue
            if var job = jobs[jobID] {
                job.state = .pending
                job.stateReason = IPPJobState.pending.defaultReason
                jobs[jobID] = job
                await emitEvent(for: job)
            }
        }
    }

    /// Start active rendering and AppleTalk PAP forwarding for `jobID` on `printer`.
    private func startActiveDelivery(jobID: Int32, printer: AirPrintBridgedPrinterConfig) async {
        guard var job = jobs[jobID], !job.state.isTerminal else { return }
        job.state = .processing
        job.stateReason = IPPJobState.processing.defaultReason
        job.processingUpTime = currentUpTimeSeconds()
        job.detail = "Rendering \(job.documentFormat) for \(printer.displayName)..."
        jobs[jobID] = job
        activeJobByPrinter[printer.id] = jobID
        lastStateChangeDate = Date()
        let gen = lifecycleGeneration
        await emitEvent(for: job)

        // Re-verify server & job state after suspension so a concurrent Cancel-Job or stop()
        // never spawns an orphan delivery task onto the AppleTalk PAP printer.
        guard lifecycleGeneration == gen,
              serverChannel != nil,
              activeJobByPrinter[printer.id] == jobID,
              let current = jobs[jobID],
              !current.state.isTerminal else {
            return
        }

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
                await self.markJobCompleted(jobID: jobID, result: result)
            } catch is CancellationError {
                // Already transitioned to `.canceled` by Cancel-Job / stop().
            } catch {
                await self.markJobAborted(jobID: jobID, errorDescription: error.localizedDescription)
            }
        }
        jobs[jobID]?.deliveryTask = task
    }

    /// Dequeue and start the next non-terminal `.pending` job for `printerSlug`, if any.
    private func pumpNextQueuedJob(for printerSlug: String) async {
        guard activeJobByPrinter[printerSlug] == nil,
              let printer = printersBySlug[printerSlug] else { return }
        while var queue = pendingQueueByPrinter[printerSlug], !queue.isEmpty {
            let nextID = queue.removeFirst()
            pendingQueueByPrinter[printerSlug] = queue
            if let nextJob = jobs[nextID], !nextJob.state.isTerminal {
                await startActiveDelivery(jobID: nextID, printer: printer)
                return
            }
        }
    }

    private func markJobCompleted(
        jobID: Int32, result: (forwardedBytes: Int, pages: Int?, detail: String)
    ) async {
        guard var job = jobs[jobID], !job.state.isTerminal else { return }
        let printerSlug = job.printerSlug
        job.deliveryTask = nil
        job.finish(.completed, upTime: currentUpTimeSeconds())
        job.impressionsCompleted = result.pages.map { Int32(clamping: $0) }
        job.forwardedBytes = result.forwardedBytes
        job.detail = result.detail
        jobs[jobID] = job
        if activeJobByPrinter[printerSlug] == jobID {
            activeJobByPrinter.removeValue(forKey: printerSlug)
            lastStateChangeDate = Date()
        }
        await emitEvent(for: job)
        await pumpNextQueuedJob(for: printerSlug)
    }

    private func markJobAborted(jobID: Int32, errorDescription: String) async {
        guard var job = jobs[jobID], !job.state.isTerminal else { return }
        let printerSlug = job.printerSlug
        job.deliveryTask = nil
        job.finish(.aborted, upTime: currentUpTimeSeconds())
        job.detail = errorDescription
        jobs[jobID] = job
        if activeJobByPrinter[printerSlug] == jobID {
            activeJobByPrinter.removeValue(forKey: printerSlug)
            lastStateChangeDate = Date()
        }
        await emitEvent(for: job)
        await pumpNextQueuedJob(for: printerSlug)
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
            incomingBytes: job.documentByteCount,
            forwardedBytes: job.forwardedBytes,
            state: job.state,
            detail: job.detail,
            timestamp: job.createdAt
        )
    }

    private func emitEvent(for job: IPPTrackedJob) async {
        if job.state.isTerminal {
            pruneFinishedJobs()
        }
        if let cb = onJobEvent {
            await cb(makeEvent(for: job))
        }
    }

    // MARK: - Job Limits & Ownership

    /// Forget the oldest finished jobs beyond `maxFinishedJobs` (RFC 8011 §5.3.7.2 leaves the
    /// length of the job history to the printer).
    private func pruneFinishedJobs() {
        let finished = jobs.values.filter { $0.state.isTerminal }.map(\.jobID).sorted()
        for id in finished.dropLast(Self.maxFinishedJobs) {
            jobs.removeValue(forKey: id)
        }
    }

    /// Reject a request whose document or job would exceed the queue limits with
    /// `server-error-busy` (RFC 8011 §13.1.5.8), so the client retries later.
    private func refuseNewDocument(
        byteCount: Int,
        isNewJob: Bool,
        request: IPPMessage,
        replyVersion: IPPVersion
    ) -> IPPMessage? {
        // RFC 8011 Appendix B.1.5.7: the printer takes no jobs, for example while shutting down.
        if isFinishing {
            return IPPMessage.response(
                version: replyVersion,
                status: .serverErrorNotAcceptingJobs,
                requestID: request.requestID,
                statusMessage: "The printer is shutting down"
            )
        }
        let unfinished = jobs.values.filter { !$0.state.isTerminal }
        let queuedBytes = unfinished.reduce(0) { $0 + $1.documentData.count }
        guard queuedBytes + byteCount > maxQueuedDocumentBytes
                || (isNewJob && unfinished.count >= Self.maxUnfinishedJobs) else {
            return nil
        }
        return IPPMessage.response(
            version: replyVersion,
            status: .serverErrorBusy,
            requestID: request.requestID,
            statusMessage: "Too many print jobs are waiting"
        )
    }

    /// (Re)start the RFC 8011 §5.4.31 timeout that aborts a held job without new documents.
    private func restartHoldTimeout(jobID: Int32) {
        jobs[jobID]?.holdTimeoutTask?.cancel()
        let timeout = multipleOperationTimeout
        jobs[jobID]?.holdTimeoutTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(Int64(timeout)))) != nil else { return }
            await self?.abortHeldJob(jobID: jobID)
        }
    }

    /// Abort a job that is still waiting for documents
    /// (`multiple-operation-time-out-action = abort-job`).
    private func abortHeldJob(jobID: Int32) async {
        guard !Task.isCancelled, let job = jobs[jobID], job.state == .pendingHeld else { return }
        // The time-out limits the wait for the next operation, not the transfer of one that has begun. Which job a
        // request belongs to is known only once it has arrived, so any request from the job's client counts.
        if let began = uploads.start(of: job.remoteAddress), ContinuousClock.now - began < Self.longestUpload {
            restartHoldTimeout(jobID: jobID)
            return
        }
        await markJobAborted(jobID: jobID, errorDescription: "Timed out waiting for the document")
    }

    /// Whether the requester may change `job` (RFC 8011 §3.3.1.1, §3.3.3: the job owner or an
    /// operator).
    ///
    /// There is no IPP authentication, so the owner is the host that created the job, and the
    /// same user name when the request gives one. A request from this computer counts as the
    /// operator.
    private func isOwner(of job: IPPTrackedJob, request: IPPMessage, remoteAddress: String) -> Bool {
        let isLocalOperator = remoteAddress == "127.0.0.1" || remoteAddress == "::1"
        guard remoteAddress == job.remoteAddress else { return isLocalOperator }
        guard let user = request.operationAttributes?.stringValue(for: "requesting-user-name"),
              !user.isEmpty else { return true }
        return user == job.requestingUser || job.requestingUser == job.remoteAddress
    }

    /// `client-error-not-authorized` reply (RFC 8011 §13.1.4.4) for another client's job.
    private func notAuthorized(request: IPPMessage, replyVersion: IPPVersion, jobID: Int32) -> IPPMessage {
        IPPMessage.response(
            version: replyVersion,
            status: .clientErrorNotAuthorized,
            requestID: request.requestID,
            statusMessage: "Job \(jobID) belongs to another client"
        )
    }

    private func makeJobAttributesGroup(
        for job: IPPTrackedJob,
        printerURI: String,
        summaryOnly: Bool,
        requestedAttributes: Set<String>? = nil
    ) -> IPPAttributeGroup {
        let jobURI = "\(printerURI)/jobs/\(job.jobID)"
        var attrs: [IPPAttribute] = [
            IPPAttribute(name: "job-uri", value: .uri(jobURI)),
            IPPAttribute(name: "job-id", value: .integer(job.jobID)),
            IPPAttribute(name: "job-state", value: .enum(job.state.rawValue)),
            IPPAttribute(name: "job-state-reasons", value: .keyword(job.stateReason)),
        ]
        if !summaryOnly {
            let kOctets = Int32(max(1, (job.documentByteCount + 1023) / 1024))
            attrs.append(contentsOf: [
                IPPAttribute(name: "job-printer-uri", value: .uri(printerURI)),
                IPPAttribute(name: "job-printer-up-time", value: .integer(currentUpTimeSeconds())),
                IPPAttribute(name: "job-name", value: .nameWithoutLanguage(job.jobName)),
                IPPAttribute(name: "job-originating-user-name", value: .nameWithoutLanguage(job.requestingUser)),
                IPPAttribute(name: "job-k-octets", value: .integer(kOctets)),
                IPPAttribute(
                    name: "job-impressions-completed", value: job.impressionsCompleted.map { .integer($0) } ?? .unknown
                ),
                IPPAttribute(name: "time-at-creation", value: .integer(job.createdUpTime)),
                // RFC 8011 §4.3.14.6–§4.3.14.7: `time-at-processing` and `time-at-completed`
                // MUST be present with out-of-band `no-value` (0x13) until the job enters those states.
                IPPAttribute(name: "time-at-processing", value: job.processingUpTime.map { .integer($0) } ?? .noValue),
                IPPAttribute(name: "time-at-completed", value: job.completedUpTime.map { .integer($0) } ?? .noValue),
            ])
        }
        // Filter by `requested-attributes` per RFC 8011 §3.2.6.1 / §3.3.4.1.
        if let requested = requestedAttributes, !requested.contains("all") {
            let includeJobDescription = requested.contains("job-description")
            let includeJobTemplate = requested.contains("job-template")
            if !includeJobDescription && !includeJobTemplate {
                attrs = attrs.filter { requested.contains($0.name) }
            }
        }
        return IPPAttributeGroup(tag: .jobAttributes, attributes: attrs)
    }

    /// Build a PWG 5100.14 `media-size` collection (`{x-dimension, y-dimension}` in hundredths of mm).
    private func makeMediaSizeCol(xDim: Int32, yDim: Int32) -> IPPValue {
        .collection([
            IPPAttribute(name: "x-dimension", value: .integer(xDim)),
            IPPAttribute(name: "y-dimension", value: .integer(yDim)),
        ])
    }

    /// The parts of a sheet that a printer leaves white, in 1/100 mm (the margins of `media-col`, PWG 5100.7).
    private typealias MediaMargins = (top: Int32, left: Int32, bottom: Int32, right: Int32)

    private func makeMediaCol(xDim: Int32, yDim: Int32, margins: MediaMargins, type: String) -> IPPValue {
        .collection([
            IPPAttribute(name: "media-size", value: makeMediaSizeCol(xDim: xDim, yDim: yDim)),
            IPPAttribute(name: "media-bottom-margin", value: .integer(margins.bottom)),
            IPPAttribute(name: "media-left-margin", value: .integer(margins.left)),
            IPPAttribute(name: "media-right-margin", value: .integer(margins.right)),
            IPPAttribute(name: "media-top-margin", value: .integer(margins.top)),
            IPPAttribute(name: "media-type", value: .keyword(type)),
        ])
    }

    /// Convert a `Foundation.Date` into an RFC 2579 / RFC 8010 §3.9 UTC ``IPPDateTime``.
    private func makeIPPDateTime(from date: Date) -> IPPDateTime {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let deci = UInt8(clamping: (comps.nanosecond ?? 0) / 100_000_000)
        return IPPDateTime(
            year: UInt16(clamping: comps.year ?? 2026),
            month: UInt8(clamping: comps.month ?? 1),
            day: UInt8(clamping: comps.day ?? 1),
            hour: UInt8(clamping: comps.hour ?? 0),
            minute: UInt8(clamping: comps.minute ?? 0),
            second: UInt8(clamping: comps.second ?? 0),
            deciseconds: deci,
            utcDirection: 0x2B, // '+'
            utcHours: 0,
            utcMinutes: 0
        )
    }

    /// A small drawing of a printer, served at `/printers/<slug>/icon.png` for PWG 5100.14 `printer-icons`.
    private static let printerIconPNG: Data = {
        var icon = RasterPage(width: 128, height: 128, dpiX: 72, dpiY: 72)
        func fill(_ xs: Range<Int>, _ ys: Range<Int>, _ gray: UInt8) {
            for y in ys {
                for x in xs { icon.setPixel(x: x, y: y, color: RasterColor(r: gray, g: gray, b: gray)) }
            }
        }
        fill(34..<94, 14..<52, 0) // paper
        fill(36..<92, 16..<52, 255)
        fill(12..<116, 50..<104, 0) // case
        fill(14..<114, 52..<102, 204)
        fill(28..<100, 84..<90, 0) // slot
        fill(100..<108, 60..<66, 102) // lamp
        return RasterPageEncoder.encodePNG(icon)
    }()

    private func isSupportedMime(_ mime: String) -> Bool {
        let base = mime.split(separator: ";").first.map(String.init) ?? mime
        return AirPrintAdvertisement.supportedPDLs.contains(base)
            || base == "image/png" || base == "application/octet-stream"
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

    /// Endings of names that nobody can register on the internet: mDNS (RFC 6762 §3), home networks (RFC 8375),
    /// `.internal` (reserved by ICANN in 2024), and two that home routers commonly give out.
    private static let localNameEndings = [".local", ".localhost", ".home.arpa", ".internal", ".lan", ".localdomain"]

    /// Whether `Host` (RFC 9110 §7.2) can only mean this computer: an IP address, a name of the local network, or
    /// one of `ownNames`: the computer's name and the one chosen for listening. A web page can't have
    /// any of these, except an address it was really loaded from.
    static func isOwnHost(_ header: String?, ownNames: [String]) -> Bool {
        var host = (header ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        // HTTP/1.0 clients may leave it out. Browsers never do.
        guard !host.isEmpty else { return true }

        if host.hasPrefix("[") {
            // `[fe80::1%25en0]:631`, RFC 3986 §3.2.2 and RFC 6874
            guard let end = host.firstIndex(of: "]") else { return false }
            let address = host[host.index(after: host.startIndex)..<end].prefix { $0 != "%" }
            return (try? SocketAddress(ipAddress: String(address), port: 0)) != nil
        }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        if host.hasSuffix(".") { host.removeLast() }
        if !host.contains(".") { return true }
        if (try? SocketAddress(ipAddress: host, port: 0)) != nil { return true }
        return ownNames.contains { [host, host + "."].contains($0.lowercased()) } || localNameEndings.contains { host.hasSuffix($0) }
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
        <p>Total IPP jobs processed: \(nextJobID - 1)</p>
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

// MARK: - Requests in Transfer

/// Knows from which clients a request is arriving at the moment.
private final class AirPrintUploads: Sendable {
    /// When each client's current requests began.
    private let starts = Mutex<[String: [UInt64: ContinuousClock.Instant]]>([:])
    private let nextID = Mutex<UInt64>(0)

    func begin(from address: String) -> UInt64 {
        let id = nextID.withLock { id in
            id += 1
            return id
        }
        starts.withLock { $0[address, default: [:]][id] = .now }
        return id
    }

    func end(_ id: UInt64, from address: String) {
        starts.withLock { starts in
            starts[address]?[id] = nil
            if starts[address]?.isEmpty == true { starts[address] = nil }
        }
    }

    /// When the latest of the client's current requests began, `nil` if there is none.
    func start(of address: String) -> ContinuousClock.Instant? {
        starts.withLock { $0[address]?.values.max() }
    }
}

// MARK: - SwiftNIO HTTP/1.1 Channel Handler

/// Per-connection SwiftNIO `NIOHTTP1` channel handler collecting HTTP request heads & bodies
/// (including `Expect: 100-continue` negotiation per RFC 8010 §4) and dispatching complete
/// requests into ``AirPrintIPPServer``.
///
/// `@unchecked` because SwiftNIO calls it, and it changes its variables, only on the event loop of its channel.
private final class AirPrintHTTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let server: AirPrintIPPServer
    private let maxBodyBytes: Int

    private var currentHead: HTTPRequestHead?
    private var bodyBuffer = Data()
    private var bodyExceededLimit = false

    private let budget: ServerResourceBudget
    /// True while this connection holds a slot of `budget`.
    private var holdsConnectionSlot = false
    /// Bytes of `bodyBuffer` reserved from `budget`.
    private var reservedBytes = 0
    /// Requests handed to the server whose response is not written yet.
    private var requestsInFlight = 0
    /// The request that is arriving, in the server's `uploads`.
    private var upload: UInt64?
    private var idleTimer: Scheduled<Void>?
    /// Address of the client, for the connection limit.
    private var peer = ""
    /// How long a connection may stay silent. Longer than the pause iOS and CUPS leave between
    /// requests on a kept-alive connection.
    private static let idleTimeout = TimeAmount.seconds(120)

    init(server: AirPrintIPPServer, maxBodyBytes: Int, budget: ServerResourceBudget) {
        self.budget = budget
        self.server = server
        self.maxBodyBytes = maxBodyBytes
    }

    func channelActive(context: ChannelHandlerContext) {
        peer = context.remoteAddress?.ipAddress ?? "unknown"
        guard budget.openConnection(from: peer) else {
            context.close(promise: nil)
            return
        }
        holdsConnectionSlot = true
        armIdleTimer(channel: context.channel)
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        idleTimer?.cancel()
        idleTimer = nil
        releaseBody()
        endUpload()
        if holdsConnectionSlot {
            holdsConnectionSlot = false
            budget.closeConnection(from: peer)
        }
        context.fireChannelInactive()
    }

    /// Drop the buffered request body and return its bytes to the budget.
    private func releaseBody() {
        bodyBuffer.removeAll(keepingCapacity: false)
        budget.release(reservedBytes)
        reservedBytes = 0
    }

    /// Note that the request which was arriving is over.
    private func endUpload() {
        if let upload { server.uploads.end(upload, from: peer) }
        upload = nil
    }

    /// (Re)start the timer that closes a silent connection (RFC 9112 §9.8).
    private func armIdleTimer(channel: any Channel) {
        idleTimer?.cancel()
        idleTimer = channel.eventLoop.scheduleTask(in: Self.idleTimeout) { [weak self] in
            guard let self, channel.isActive else { return }
            if self.requestsInFlight > 0 {
                self.armIdleTimer(channel: channel)
            } else {
                channel.close(promise: nil)
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard holdsConnectionSlot else { return }
        armIdleTimer(channel: context.channel)
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            currentHead = head
            releaseBody()
            endUpload()
            if head.method == .POST { upload = server.uploads.begin(from: peer) }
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
            if bodyBuffer.count + readable > maxBodyBytes || !budget.reserve(readable) {
                bodyExceededLimit = true
                releaseBody()
                return
            }
            reservedBytes += readable
            if let bytes = chunk.readBytes(length: readable) {
                bodyBuffer.append(contentsOf: bytes)
            }

        case .end:
            guard let head = currentHead else { return }
            let body = bodyBuffer
            let tooLarge = bodyExceededLimit
            currentHead = nil
            // The body still takes its memory while the request is handled, so its bytes go back after that.
            let heldBytes = reservedBytes
            reservedBytes = 0
            bodyBuffer = Data()
            bodyExceededLimit = false

            let keepAlive = head.isKeepAlive
            let httpVersion = head.version
            let hostHeader = head.headers.first(name: "Host")
            let contentType = head.headers.first(name: "Content-Type")
            let remoteAddr = peer
            let channel = context.channel
            let srv = self.server
            let budget = self.budget

            if tooLarge {
                budget.release(heldBytes)
                endUpload()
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

            requestsInFlight += 1
            // The job waits for its document until the request was handled.
            let upload = self.upload
            self.upload = nil
            Task {
                let result = await srv.handleHTTPRequest(
                    method: head.method,
                    uri: head.uri,
                    hostHeader: hostHeader,
                    contentType: contentType,
                    remoteAddress: remoteAddr,
                    body: body
                )
                budget.release(heldBytes)
                if let upload { srv.uploads.end(upload, from: remoteAddr) }
                Self.writeResponse(
                    on: channel,
                    version: httpVersion,
                    status: result.status,
                    contentType: result.contentType,
                    body: result.body,
                    keepAlive: keepAlive
                )
                channel.eventLoop.execute { self.requestsInFlight -= 1 }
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
