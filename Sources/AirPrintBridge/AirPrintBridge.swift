// AirPrintBridge.swift
// AirPrintBridge
//
// High-level AirPrint / IPP 2.0-to-AppleTalk printer bridge coordinator combining:
// - ``AirPrintIPPServer`` (SwiftNIO HTTP/1.1 IPP 2.0 listener)
// - ``AirPrintBonjourAdvertiser`` (`_ipp._tcp` + `_universal._sub._ipp._tcp` Bonjour/Avahi)
// - ``AirPrintJobRenderer`` (PDF / Apple URF / PWG-Raster / PostScript / text -> vintage wire streams)
// - ``PAPClient`` / ``PAPPrinterResolver`` (AppleTalk PAP job delivery & authentic status decoding,
//   including 2-byte binary ``ImageWriterStatusBitmask`` decoding for real ImageWriter II/LQ printers).
//
// Authoritative specifications:
// - Inside AppleTalk, Second Edition (1990), Ch. 7 (NBP), Ch. 10 (PAP)
// - docs/reverse-engineering/05-printers.md (ImageWriter II/LQ binary PAP status bitmask,
//   DeskWriter CR-terminated `"status:idle\r"`, LaserWriter `"status: idle"`)
// - RFC 8010 / RFC 8011 / PWG 5100.14 / Apple AirPrint 1.4+

#if !os(WASI)

public import Foundation
public import AppleTalkCore
import Logging
public import PAPProtocol

// MARK: - Live Bridge Status Snapshot

/// Immutable runtime status snapshot of a running ``AirPrintBridge`` instance,
/// consumed by `AfterTalkGUI`, `AfterTalkCLI`, and `AfterTalkMCP`.
public struct AirPrintBridgeSnapshot: Equatable, Sendable {
    /// Whether the IPP 2.0 listener is currently accepting requests.
    public let isRunning: Bool
    /// Bind host configured on the listener.
    public let bindHost: String
    /// Actual bound TCP port (`0` when stopped).
    public let boundPort: UInt16
    /// Reachable host IPv4 string used in Bonjour `adminurl=` and display URLs.
    public let advertisedHost: String
    /// Whether Bonjour (`_ipp._tcp` + `_universal._sub._ipp._tcp`) advertisement is enabled.
    public let bonjourEnabled: Bool
    /// Bridged AppleTalk printers currently shared via AirPrint.
    public let printers: [AirPrintBridgedPrinterConfig]
    /// The AppleTalk networks on which it looks for the printers.
    public let networks: [AppleTalkServedNetwork]
    /// Recent IPP job events (newest first).
    public let recentJobs: [AirPrintJobEvent]

    public init(
        isRunning: Bool,
        bindHost: String,
        boundPort: UInt16,
        advertisedHost: String,
        bonjourEnabled: Bool,
        printers: [AirPrintBridgedPrinterConfig],
        networks: [AppleTalkServedNetwork],
        recentJobs: [AirPrintJobEvent]
    ) {
        self.isRunning = isRunning
        self.bindHost = bindHost
        self.boundPort = boundPort
        self.advertisedHost = advertisedHost
        self.bonjourEnabled = bonjourEnabled
        self.printers = printers
        self.networks = networks
        self.recentJobs = recentJobs
    }
}

// MARK: - AirPrint Bridge Actor

/// End-to-end AirPrint / IPP 2.0-to-AppleTalk printer bridge actor.
///
/// Advertises selected Classic AppleTalk printers over Bonjour (`_ipp._tcp` +
/// `_universal._sub._ipp._tcp`), accepts incoming AirPrint/IPP jobs over HTTP/1.1,
/// renders PDF / Apple URF / PWG-Raster / PostScript / plain text into each target
/// printer's native wire language, and transmits jobs over AppleTalk PAP (or a custom
/// delivery closure in loopback tests).
public actor AirPrintBridge {
    private let logger = Logger(label: "com.codebutler.aftertalk.airprint.bridge")
    private let configuration: AirPrintBridgeConfiguration
    /// Has a client on each network.
    private let networkService: AppleTalkNetworkService<AppleTalkClient>?
    /// Connections that a test gave.
    private let givenClients: [AppleTalkClient]
    private let customDeliverer: AirPrintJobDeliverer?
    private let customStatusProber: AirPrintStatusProber?
    private let onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)?

    private var ippServer: AirPrintIPPServer?
    private var bonjourAdvertiser: AirPrintBonjourAdvertiser?
    private var _boundPort: UInt16 = 0
    private var _advertisedHost: String = "127.0.0.1"

    /// True while a job or status probe uses the AppleTalk sockets.
    private var isPAPBusy = false
    /// Operations waiting for the sockets, in arrival order.
    private var papWaiters: [CheckedContinuation<Void, Never>] = []
    /// Last status received from each printer, by slug.
    private var lastStatus: [String: AirPrintLivePrinterStatus] = [:]

    /// Creates a bridge to the printers on `networks`, wherever they are. Without networks nothing can be printed.
    public init(
        configuration: AirPrintBridgeConfiguration,
        networks: AppleTalkNetworks?,
        onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        networkService = networks.map { networks in
            AppleTalkNetworkService(on: networks) {
                try await AppleTalkClient.open(on: $0)
            } stop: {
                await $0.io.close()
            }
        }
        givenClients = []
        customDeliverer = nil
        customStatusProber = nil
        self.onJobEvent = onJobEvent
    }

    /// Lets tests give the connections.
    init(configuration: AirPrintBridgeConfiguration, clients: [AppleTalkClient]) {
        self.configuration = configuration
        networkService = nil
        givenClients = clients
        customDeliverer = nil
        customStatusProber = nil
        onJobEvent = nil
    }

    /// Create an ``AirPrintBridge`` with injected delivery and status callbacks (for loopback tests
    /// or custom forwarding pipelines).
    public init(
        configuration: AirPrintBridgeConfiguration,
        deliverJob: @escaping AirPrintJobDeliverer,
        probeStatus: AirPrintStatusProber? = nil,
        onJobEvent: (@Sendable (AirPrintJobEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        networkService = nil
        givenClients = []
        self.customDeliverer = deliverJob
        self.customStatusProber = probeStatus
        self.onJobEvent = onJobEvent
    }

    /// Bound HTTP/IPP TCP port (`0` when stopped).
    public var boundPort: UInt16 { _boundPort }

    /// Advertised host IPv4 address used in display URLs and Bonjour `adminurl=`.
    public var advertisedHost: String { _advertisedHost }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Starts the HTTP/1.1 IPP 2.0 listener and a client on each AppleTalk network, and publishes the
    /// Bonjour AirPrint records. A bridge that was stopped can't start again.
    public func start() async throws -> UInt16 {
        if ippServer != nil {
            return _boundPort
        }
        guard !isStarting else {
            throw AirPrintServerError.bindFailed("AirPrint bridge start already in progress")
        }
        guard !configuration.activePrinters.isEmpty else {
            throw AirPrintConfigError.noPrintersConfigured
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        if let networkService {
            try await networkService.start()
            guard lifecycleGeneration == gen else { throw CancellationError() }
        }

        let deliverer: AirPrintJobDeliverer
        if let custom = customDeliverer {
            deliverer = custom
        } else {
            deliverer = { [weak self] job in
                guard let self else {
                    throw AirPrintServerError.notStarted
                }
                return try await self.renderAndForwardViaAppleTalk(job)
            }
        }

        let statusProber: AirPrintStatusProber?
        if let custom = customStatusProber {
            statusProber = custom
        } else if networkService != nil || !givenClients.isEmpty {
            statusProber = { [weak self] printer in
                guard let self else { return .idle }
                return await self.probeAppleTalkPrinterStatus(printer)
            }
        } else {
            statusProber = nil
        }

        let server = AirPrintIPPServer(
            configuration: configuration,
            deliverJob: deliverer,
            probeStatus: statusProber,
            onJobEvent: onJobEvent
        )
        let port: UInt16
        do {
            port = try await server.start()
        } catch {
            await networkService?.stop()
            throw error
        }
        guard lifecycleGeneration == gen else {
            await server.stop()
            throw CancellationError()
        }
        self.ippServer = server
        self._boundPort = port
        self._advertisedHost = (configuration.bindHost != "0.0.0.0" && configuration.bindHost != "::")
            ? configuration.bindHost
            : (LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1")

        if configuration.enableBonjour {
            let advertiser = AirPrintBonjourAdvertiser()
            advertiser.start(
                printers: configuration.activePrinters,
                host: _advertisedHost,
                port: port
            )
            self.bonjourAdvertiser = advertiser
        }

        return port
    }

    /// Number of accepted jobs that are being printed or wait for their printer.
    public func unprintedJobCount() async -> Int {
        await ippServer?.unprintedJobCount ?? 0
    }

    /// Takes the printers off Bonjour, refuses new documents, and prints the accepted ones.
    /// Call it before ``stop()``, which discards them.
    public func finishAcceptedJobs() async {
        bonjourAdvertiser?.stop()
        bonjourAdvertiser = nil
        await ippServer?.finishAcceptedJobs()
    }

    /// Gracefully stop Bonjour advertisement, the IPP 2.0 listener, and owned AppleTalk I/O.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        if let advertiser = bonjourAdvertiser {
            bonjourAdvertiser = nil
            advertiser.stop()
        }
        if let server = ippServer {
            ippServer = nil
            await server.stop()
        }
        await networkService?.stop()
        _boundPort = 0
    }

    /// Capture a live runtime snapshot of the bridge and its tracked IPP jobs.
    public func snapshot() async -> AirPrintBridgeSnapshot {
        let jobs = await ippServer?.listTrackedJobs() ?? []
        return AirPrintBridgeSnapshot(
            isRunning: ippServer != nil,
            bindHost: configuration.bindHost,
            boundPort: _boundPort,
            advertisedHost: _advertisedHost,
            bonjourEnabled: configuration.enableBonjour,
            printers: configuration.activePrinters,
            networks: (await networkService?.places ?? []).map { AppleTalkServedNetwork($0, address: $0.server?.address) },
            recentJobs: jobs
        )
    }

    private var clients: [AppleTalkClient] {
        get async { await networkService?.serversByNetwork ?? givenClients }
    }

    // MARK: - Live AppleTalk PAP Rendering & Delivery

    /// Run `operation` while no other PAP or NBP operation of this bridge is active.
    ///
    /// Every client shares one DDP reply socket and one datagram queue on each network, and PAP replies
    /// (*Inside AppleTalk* Ch. 10) are matched by their reader, so two concurrent operations
    /// would take and drop each other's packets.
    private func withPAPAccess<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        if isPAPBusy {
            await withCheckedContinuation { papWaiters.append($0) }
        } else {
            isPAPBusy = true
        }
        // Hand the socket to the next waiter directly, so arrival order is kept.
        defer {
            if papWaiters.isEmpty {
                isPAPBusy = false
            } else {
                papWaiters.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Render `job` and send it to its printer once the reply socket is free.
    func renderAndForwardViaAppleTalk(_ job: AirPrintSubmittedJob) async throws -> (forwardedBytes: Int, pages: Int?, detail: String) {
        guard networkService != nil || !givenClients.isEmpty else {
            throw AirPrintServerError.notStarted
        }

        let driver = try PrinterDrivers.driver(for: job.printer.printerType)
        let rendered = try await AirPrintJobRenderer.renderAsync(
            documentData: job.documentData,
            declaredMimeType: job.documentFormat,
            title: job.jobName,
            targetPrinterType: job.printer.printerType,
            colorMode: job.colorRequested && job.printer.colorSupported
        )

        return try await withPAPAccess {
            try await sendRenderedJob(rendered, for: job, with: driver)
        }
    }

    /// Resolve the job's printer and send all copies to it.
    private func sendRenderedJob(
        _ rendered: AirPrintRenderedJob,
        for job: AirPrintSubmittedJob,
        with driver: any PrinterDriver
    ) async throws -> (forwardedBytes: Int, pages: Int?, detail: String) {
        let (client, resolved) = try await locate(job.printer, with: driver)
        let link = PrinterLink(client, object: resolved.name)
        let copyCount = max(1, job.copies)
        for copyIdx in 0..<copyCount {
            try Task.checkCancellation()
            try await driver.send(rendered.wireData, to: resolved.address, over: link, status: nil, progress: nil)
            logger.info("Forwarded AirPrint job #\(job.jobID) copy \(copyIdx + 1)/\(copyCount) (\(rendered.wireData.count) B) -> \(resolved.name) (\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket))")
        }

        let copySuffix = copyCount > 1 ? " ×\(copyCount)" : ""
        let detail = "\(rendered.summary) -> \(resolved.name)\(copySuffix)"
        let pages = rendered.pageCount > 0 ? rendered.pageCount * copyCount : nil
        return (rendered.wireData.count * copyCount, pages, detail)
    }

    /// Finds the network that the printer is on.
    private func locate(
        _ printer: AirPrintBridgedPrinterConfig, with driver: any PrinterDriver
    ) async throws -> (client: AppleTalkClient, printer: ResolvedPAPPrinter) {
        // The address of a printer that needs its name was looked up (NBP). Another
        // cable may reuse the entire address, especially for network zero
        // (Inside AppleTalk, ch. 4). Fail closed if that cable goes away.
        let target = Self.resolverTarget(for: printer)
        if printer.printerType.needsName, !printer.interface.isEmpty,
           (try? AddressParser.parseAddress(target)) != nil {
            // A live interface can become secondary after discovery. Only
            // broadcast searches need the deduplicated serversByNetwork list.
            let interfaces = await networkService?.servers ?? givenClients
            guard let client = interfaces.first(where: { $0.interface == printer.interface }) else {
                throw PAPPrinterResolutionError.notFound(target: target, zone: printer.zone)
            }
            return (client, try await Self.resolve(printer, on: client))
        }
        var clients = await clients
        // Two networks can have printers with the same name.
        if let known = clients.firstIndex(where: { $0.interface == printer.interface }) {
            let client = clients.remove(at: known)
            if clients.isEmpty { return (client, try await Self.resolve(printer, on: client)) }
            if let found = try? await Self.locate(printer, with: driver, on: client) { return (client, found) }
        } else if clients.count == 1 {
            return (clients[0], try await Self.resolve(printer, on: clients[0]))
        }
        return try await withThrowingTaskGroup { group in
            for client in clients {
                group.addTask { (client, try await Self.locate(printer, with: driver, on: client)) }
            }
            var problem: any Error = PAPPrinterResolutionError.notFound(target: Self.resolverTarget(for: printer), zone: printer.zone)
            while let result = await group.nextResult() {
                switch result {
                case .success(let found):
                    group.cancelAll()
                    return found
                case .failure(let error): problem = error
                }
            }
            try Task.checkCancellation()
            throw problem
        }
    }

    /// Resolves `printer` on one of several networks. An address alone does not tell on which of them the
    /// printer is, so it has to answer there.
    private static func locate(
        _ printer: AirPrintBridgedPrinterConfig, with driver: any PrinterDriver, on client: AppleTalkClient
    ) async throws -> ResolvedPAPPrinter {
        let resolved = try await resolve(printer, on: client)
        if (try? AddressParser.parseAddress(resolverTarget(for: printer))) != nil {
            _ = try await driver.status(of: resolved.address, over: PrinterLink(client, object: resolved.name))
        }
        return resolved
    }

    private static func resolve(
        _ printer: AirPrintBridgedPrinterConfig, on client: AppleTalkClient
    ) async throws -> ResolvedPAPPrinter {
        try await PAPPrinterResolver.resolve(
            target: resolverTarget(for: printer),
            zone: printer.zone,
            nbpTypes: printer.printerType.allNBPTypes,
            io: client.io,
            localAddress: client.address,
            replySocket: client.socket,
            router: client.router
        )
    }

    /// The printer's name, or its address if it has no name.
    ///
    /// Node numbers are assigned anew whenever a device starts (*Inside AppleTalk, 2nd Ed.*, Ch. 4), so the address
    /// found when the printer was added may belong to another one by now. Its name is looked up each time (Ch. 7).
    private static func resolverTarget(for printer: AirPrintBridgedPrinterConfig) -> String {
        printer.appleTalkTarget.isEmpty ? printer.address : printer.appleTalkTarget
    }

    /// Query live PAP status of an AppleTalk printer and map it to RFC 8011 `printer-state` /
    /// `printer-state-reasons`, decoding binary ``ImageWriterStatusBitmask`` for ImageWriter II/LQ
    /// and ASCII `"status: ..."` for LaserWriter/DeskWriter (`docs/reverse-engineering/05-printers.md`).
    func probeAppleTalkPrinterStatus(_ printer: AirPrintBridgedPrinterConfig) async -> AirPrintLivePrinterStatus {
        // A job may hold the reply socket for minutes, so answer from the last known status
        // instead of making the IPP client wait.
        guard !isPAPBusy else {
            return lastStatus[printer.id] ?? .idle
        }
        let status = (try? await withPAPAccess {
            await queryPrinterStatus(printer)
        }) ?? .idle
        lastStatus[printer.id] = status
        return status
    }

    /// Resolve `printer` and read its PAP status.
    private func queryPrinterStatus(_ printer: AirPrintBridgedPrinterConfig) async -> AirPrintLivePrinterStatus {
        guard let driver = try? PrinterDrivers.driver(for: printer.printerType) else { return .idle }
        guard let (client, resolved) = try? await locate(printer, with: driver) else {
            return AirPrintLivePrinterStatus(state: 5, reasons: ["offline-report"], message: "Printer not found on AppleTalk")
        }

        guard let status = try? await driver.status(of: resolved.address, over: PrinterLink(client, object: resolved.name)) else {
            return .idle
        }
        return Self.mapPAPStatusToIPP(rawStatus: status.flags, textStatus: status.text, printerType: printer.printerType)
    }


    /// Translate raw PAP status bytes into RFC 8011 `printer-state` & `printer-state-reasons`.
    ///
    /// Verified against `docs/reverse-engineering/05-printers.md`:
    /// - ImageWriter II & LQ return a 2-byte binary bitmask (`ImageWriterStatusBitmask`).
    /// - LaserWriter (`"status: idle"`) & DeskWriter (`"status:idle\r"`) return ASCII status strings.
    public static func mapPAPStatusToIPP(
        rawStatus: Data,
        textStatus: String,
        printerType: ClassicPrinterType
    ) -> AirPrintLivePrinterStatus {
        if printerType.usesBinaryPAPStatus && rawStatus.count >= 2 {
            let b0 = rawStatus[rawStatus.startIndex]
            let b1 = rawStatus[rawStatus.startIndex + 1]
            var reasons: [String] = []
            if (b0 & ImageWriterStatusBitmask.outOfPaperBit) != 0 { reasons.append("media-empty-error") }
            if (b0 & ImageWriterStatusBitmask.coverOpenBit) != 0 { reasons.append("cover-open-error") }
            if (b0 & ImageWriterStatusBitmask.paperJamBit) != 0 { reasons.append("media-jam-error") }
            if (b0 & ImageWriterStatusBitmask.offlineBit) != 0 { reasons.append("offline-report") }
            if !reasons.isEmpty {
                return AirPrintLivePrinterStatus(state: 5, reasons: reasons, message: "Printer attention required")
            }
            if (b1 & ImageWriterStatusBitmask.busyBit) != 0 {
                return AirPrintLivePrinterStatus(state: 4, reasons: ["none"], message: "Busy")
            }
            return .idle
        }

        let lower = printerCondition(in: textStatus)
        if lower.contains("paper out") || lower.contains("out of paper") {
            return AirPrintLivePrinterStatus(state: 5, reasons: ["media-empty-error"], message: textStatus)
        }
        if lower.contains("cover open") {
            return AirPrintLivePrinterStatus(state: 5, reasons: ["cover-open-error"], message: textStatus)
        }
        if lower.split(whereSeparator: { !$0.isLetter }).contains(where: { ["jam", "jams", "jammed"].contains($0) }) {
            return AirPrintLivePrinterStatus(state: 5, reasons: ["media-jam-error"], message: textStatus)
        }
        if lower.contains("busy") || lower.contains("printing") || lower.contains("waiting") {
            return AirPrintLivePrinterStatus(state: 4, reasons: ["none"], message: textStatus)
        }
        return AirPrintLivePrinterStatus(state: 3, reasons: ["none"], message: textStatus.isEmpty ? "Ready" : textStatus)
    }

    /// The part of a status text that tells the state of the printer, in lowercase.
    ///
    /// A PostScript printer lists fields, such as `%%[ job: Report; document: Jam; status: busy; source: AppleTalk ]%%`
    /// (LaserWriter 8 reads `status: ` and `status: PrinterError: `, docs/reverse-engineering/05-printers.md). The
    /// names of the job, its owner and its document are free text and say nothing about the printer.
    private static func printerCondition(in statusText: String) -> String {
        let fields = statusText.lowercased()
            .split(separator: ";")
            .map { field -> (key: String, text: String) in
                let text = field.trimmingCharacters(in: CharacterSet(charactersIn: "%[] ").union(.whitespacesAndNewlines))
                guard let colon = text.firstIndex(of: ":") else { return ("", text) }
                return (text[..<colon].trimmingCharacters(in: .whitespaces), text)
            }
        // The printer's own fields follow the names, which may themselves hold a semicolon.
        let status = fields.last { $0.key == "status" }
        let error = fields.last { $0.key == "printererror" }
        if status != nil || error != nil {
            return [status?.text, error?.text].compactMap { $0 }.joined(separator: "; ")
        }
        return fields.filter { !["job", "document", "user"].contains($0.key) }.map(\.text).joined(separator: "; ")
    }

    // MARK: - NBP Discovery Helper

    /// The printers that `clients` find, as ``discoverAppleTalkPrinters(with:zone:timeout:typeFilter:)`` finds them.
    public static func discoverAppleTalkPrinters(
        on clients: [AppleTalkClient],
        zone: String = "*",
        timeout: Duration = .seconds(3),
        typeFilter: Set<ClassicPrinterType>? = nil
    ) async throws -> [AirPrintBridgedPrinterConfig] {
        if clients.count == 1 {
            return try await discoverAppleTalkPrinters(with: clients[0], zone: zone, timeout: timeout, typeFilter: typeFilter)
        }
        let found = await withTaskGroup { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    // A network that went away must not hide the printers on the others.
                    (index, (try? await discoverAppleTalkPrinters(
                        with: client, zone: zone, timeout: timeout, typeFilter: typeFilter
                    )) ?? [])
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        try Task.checkCancellation()
        return AirPrintBridgeConfiguration.deduplicateSlugs(found.sorted { $0.0 < $1.0 }.flatMap(\.1))
    }

    /// Discover all Classic AppleTalk printers via NBP and convert them into ready-to-share
    /// ``AirPrintBridgedPrinterConfig`` descriptors. Printers without a driver
    /// (``PrinterDrivers``) are left out.
    public static func discoverAppleTalkPrinters(
        with client: AppleTalkClient,
        zone: String = "*",
        timeout: Duration = .seconds(3),
        typeFilter: Set<ClassicPrinterType>? = nil
    ) async throws -> [AirPrintBridgedPrinterConfig] {
        let tuples = try await client.lookUp(type: "=", zone: zone, timeout: timeout)

        var discovered: [AirPrintBridgedPrinterConfig] = []
        for tuple in tuples {
            guard let kind = ClassicPrinterType.from(nbpType: tuple.type),
                  PrinterDrivers.driver(forNBPType: tuple.type) != nil else { continue }
            if let filter = typeFilter, !filter.contains(kind) { continue }
            let addr = "\(tuple.network).\(tuple.node).\(tuple.socket)"
            discovered.append(AirPrintBridgedPrinterConfig(
                displayName: tuple.object,
                appleTalkTarget: "\(tuple.object):\(tuple.type)",
                printerType: kind,
                zone: tuple.zone,
                address: addr,
                interface: client.interface,
                enabled: true
            ))
        }
        return AirPrintBridgeConfiguration.deduplicateSlugs(discovered)
    }
}
#endif
