// PrintSharing+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `PrintSharingService` (AppleTalk PAP virtual
// printers + virtual LPR TCP server) and co-located WASM host imports/exports
// for Ghostscript PDF conversion and browser download/open handoff.

#if os(WASI)

import Foundation
import AppleTalkCore
import PAPProtocol
import HostPolledExecutor

// MARK: - Print Sharing WASM Host Imports & C-ABI Exports

/// Delivers a completed AppleTalk PAP print job's metadata JSON and raw spool bytes
/// (PostScript or pre-rendered PDF) to the browser host for Ghostscript WASM PDF
/// conversion, Blob caching, and automatic `.pdf` download.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_print_job_received")
func aftertalk_print_job_received(
    _ metaPtr: UnsafeRawPointer?,
    _ metaLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

/// Requests that the browser host open (`download == 0`) or re-download (`download != 0`)
/// the converted PDF cached for `jobID`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_print_job_open")
func aftertalk_print_job_open(
    _ jobIDPtr: UnsafeRawPointer?,
    _ jobIDLen: Int32,
    _ download: Int32
)

/// Opens and focuses AfterTalk's Printing Activity window (used by browser print notifications
/// and automated demo verification).
@_expose(wasm, "aftertalk_open_printers")
@_cdecl("aftertalk_open_printers")
func aftertalk_open_printers() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        if let app = wasiAppState { app.openActivityWindow(of: app.printSharingService) }
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Opens and focuses AfterTalk's LaserWriter Utility window (used by browser demo
/// actions and automated screenshot verification).
@_expose(wasm, "aftertalk_open_laserwriter_utility")
@_cdecl("aftertalk_open_laserwriter_utility")
func aftertalk_open_laserwriter_utility() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        wasiAppState?.openLaserWriterUtilityWindow()
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Updates the status of an in-flight browser print job after Ghostscript WASM conversion.
///
/// - `status`: `0` = converting, `1` = PDF ready, `< 0` = conversion error.
/// - `pdfByteCount`: size of the resulting `%PDF-` document when `status == 1` (`<= 0` leaves existing byte count).
@_expose(wasm, "aftertalk_print_job_status")
@_cdecl("aftertalk_print_job_status")
func aftertalk_print_job_status(
    _ jobIDPtr: UnsafeRawPointer?,
    _ jobIDLen: Int32,
    _ status: Int32,
    _ pdfByteCount: Int32,
    _ detailPtr: UnsafeRawPointer?,
    _ detailLen: Int32,
    _ filenamePtr: UnsafeRawPointer?,
    _ filenameLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let idStr = wasiUTF8String(jobIDPtr, jobIDLen)
    guard let uuid = UUID(uuidString: idStr) else { return }
    let detail = wasiUTF8String(detailPtr, detailLen)
    let filename = wasiUTF8String(filenamePtr, filenameLen)

    MainActor.assumeIsolated {
        guard let printing = wasiAppState?.printSharingService else { return }
        if status == 1 {
            let safeName = filename.isEmpty ? "\(uuid.uuidString).pdf" : filename
            let virtualPath = "\(PlatformBridge.printJobVirtualPrefix)\(uuid.uuidString)/\(safeName)"
            printing.updateReceivedJob(
                id: uuid,
                format: "PDF",
                detail: detail.isEmpty ? "Converted to PDF (\(safeName))" : detail,
                outputPath: .some(virtualPath),
                byteCount: pdfByteCount > 0 ? Int(pdfByteCount) : nil
            )
        } else if status == 0 {
            printing.updateReceivedJob(
                id: uuid,
                format: "Converting...",
                detail: detail.isEmpty ? "Converting PostScript to PDF..." : detail
            )
        } else {
            printing.updateReceivedJob(
                id: uuid,
                format: "Error",
                detail: detail.isEmpty ? "PostScript to PDF conversion failed." : detail,
                outputPath: .some(nil)
            )
        }
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

// MARK: - PrintSharingService WASI Backend

extension PrintSharingService {
    /// The demo page starts its printer itself.
    static let startsAgainAtLaunch = false
    /// The virtual network has no free port to choose from.
    static let ephemeralLPRPort = LPRConstants.defaultPort


    /// The browser always offers finished PDFs as downloads.
    func prepareOutput() throws {
        destinationKind = PrintDestinationKind.savePDF.rawValue
        if outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outputDirectory = "/Downloads/AfterTalk Prints"
        }
    }

    /// Sanitizes a PostScript `%%Title:` or fallback job name into a clean `.pdf` download filename.
    ///
    /// Strips control characters and path separators, collapses whitespace, and always guarantees
    /// a `.pdf` suffix (never `.ps`).
    private nonisolated static func makeSafePDFFilename(title: String?, printerName: String) -> String {
        let raw = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var stem = raw.isEmpty ? printerName : raw
        if stem.lowercased().hasSuffix(".pdf") {
            stem = String(stem.dropLast(4))
        } else if stem.lowercased().hasSuffix(".ps") {
            stem = String(stem.dropLast(3))
        }
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var cleaned = ""
        var prevUnderscore = false
        for scalar in stem.unicodeScalars {
            let ch = Character(scalar)
            if scalar.value < 0x20 || scalar.value == 0x7F || forbidden.contains(ch) {
                if !prevUnderscore && !cleaned.isEmpty {
                    cleaned.append("_")
                    prevUnderscore = true
                }
            } else if ch.isWhitespace {
                if !prevUnderscore && !cleaned.isEmpty {
                    cleaned.append(" ")
                    prevUnderscore = true
                }
            } else {
                cleaned.append(ch)
                prevUnderscore = false
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ._"))
        let base = trimmed.isEmpty ? "AfterTalk_Print_Job" : String(trimmed.prefix(80))
        return "\(base).pdf"
    }

    /// Encodes browser print-job metadata as JSON via `JSONEncoder`.
    private struct PrintJobBridgeMeta: Encodable {
        let jobID: String
        let printerName: String
        let printerType: String
        let documentTitle: String
        let suggestedFilename: String
        let fromAddress: String
        let payloadKind: String
    }

    private nonisolated static func encodeMetaJSON(_ meta: PrintJobBridgeMeta) -> String {
        guard let data = try? JSONEncoder().encode(meta),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Runs real AppleTalk PAP virtual printer(s) (`PAPMultiPrinterServer` / `PAPServer`)
    /// directly on `WASIVirtualEnvironment.node` (`wasm0`), registering `<PrinterName>:<NBPType>@*`
    /// on the node's Names Information Socket (DDP socket 2; *Inside AppleTalk, 2nd Ed.*
    /// Ch. 7 pp. 7-9–7-18, Ch. 10 pp. 10-4–10-20, Ch. 14 pp. 14-7–14-33).
    ///
    /// Received LaserWriter PostScript jobs are handed to the browser host via
    /// `aftertalk_print_job_received` for lazy-loaded Ghostscript WASM conversion to PDF;
    /// ImageWriter II/LQ and HP DeskWriter jobs are decoded in pure Swift to PDF 1.4 before
    /// delivery to the same browser PDF download/cache pipeline.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: PrintServerServiceConfiguration,
        networks: AppleTalkNetworks
    ) async throws {
        _ = networks
        if configuration.enableLPR {
            let printerName = configuration.printerName
            let lprCallback: @Sendable (LPRReceivedJob) async -> Void = { [weak self] job in
                let title = job.title
                let suggestedFilename = Self.makeSafePDFFilename(title: title, printerName: printerName)
                let prepared = WASILPRServer.prepareBrowserPayload(for: job)
                let initialDetail = prepared.payloadKind == "pdf"
                    ? "Preparing PDF..."
                    : "Converting PostScript to PDF with Ghostscript..."
                let record = ReceivedPrintJobRecord(
                    id: job.id,
                    title: title,
                    fromAddress: job.peerAddress,
                    byteCount: job.data.count,
                    receivedAt: job.receivedAt,
                    format: "Converting...",
                    detail: initialDetail,
                    outputPath: nil,
                    transport: .lpr,
                    printerType: .laserWriter,
                    userHost: job.userHostDisplay,
                    queue: job.effectiveQueue
                )
                await MainActor.run { [weak self] in
                    self?.recordReceivedJob(record)
                    let metaJSON = Self.encodeMetaJSON(PrintJobBridgeMeta(
                        jobID: job.id.uuidString,
                        printerName: printerName,
                        printerType: ClassicPrinterType.laserWriter.rawValue,
                        documentTitle: title,
                        suggestedFilename: suggestedFilename,
                        fromAddress: job.userHostDisplay,
                        payloadKind: prepared.payloadKind
                    ))
                    WASIAssetRegistry.notifyPrintJobReceived(metaJSON: metaJSON, data: prepared.payloadData)
                }
            }

            let lpr = WASILPRServer(
                printerName: printerName,
                port: configuration.lprPort,
                onJobReceived: lprCallback
            )
            run.onStop { await lpr.stop() }
            let port = try await lpr.start()
            try run.checkWanted()
            showLPR(lpr, host: "10.0.2.1", port: port)
        }

        let printers = configuration.buildPAPConfigurations()
        var hosted: PAPMultiPrinterServer?
        if !printers.isEmpty {
            // Ensure AfterTalk's EtherTalk Phase 2 node has completed AARP address acquisition
            // before opening PAP Session Listening Sockets and registering NBP names.
            _ = try await WASIVirtualEnvironment.node.start()
            try run.checkWanted()

            let resolver = peerNameResolver
            let greenBar = configuration.greenBarPaper
            let jobCallback: @Sendable (PAPReceivedJob) async -> Void = { [weak self] job in
                let rawTitle = job.metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (rawTitle?.isEmpty == false) ? rawTitle! : "\(job.printerType.displayName) Job"
                let peerName = await resolver?(job.sourceAddress)
                let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                let suggestedFilename = Self.makeSafePDFFilename(title: rawTitle, printerName: job.printerName)

                // Determine payload kind: LaserWriter jobs carry raw PostScript for in-browser
                // Ghostscript WASM conversion; raster classic printers decode in pure Swift to PDF.
                let payloadKind: String
                let payloadData: Data
                let initialFormat: String
                let initialDetail: String
                var conversionError: String? = nil

                switch job.printerType {
                case .laserWriter:
                    payloadKind = "postscript"
                    payloadData = job.data
                    initialFormat = "Converting..."
                    initialDetail = "Converting PostScript to PDF with Ghostscript..."
                case .imageWriterII, .imageWriterLQ:
                    let decoder = ImageWriterDecoder(
                        options: ImageWriterDecoderOptions(
                            model: job.printerType == .imageWriterLQ ? .imageWriterLQ : .imageWriterII,
                            greenBarPaper: greenBar
                        )
                    )
                    let decoded = decoder.decode(job.data)
                    if !decoded.pages.isEmpty {
                        payloadKind = "pdf"
                        payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                        initialFormat = "Converting..."
                        initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                    } else {
                        payloadKind = "error"
                        payloadData = Data()
                        initialFormat = "Error"
                        initialDetail = "ImageWriter job produced no printable pages."
                        conversionError = initialDetail
                    }
                case .deskWriter:
                    let decoded = PCL3Decoder().decode(job.data)
                    if !decoded.pages.isEmpty {
                        payloadKind = "pdf"
                        payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                        initialFormat = "Converting..."
                        initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                    } else {
                        payloadKind = "error"
                        payloadData = Data()
                        initialFormat = "Error"
                        initialDetail = "DeskWriter PCL3 job produced no printable pages."
                        conversionError = initialDetail
                    }
                case .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500, .laserWriter300:
                    // AfterTalk never pretends to be one (``ClassicPrinterType/canBeHosted``), so no job arrives.
                    payloadKind = "error"
                    payloadData = Data()
                    initialFormat = "Error"
                    initialDetail = "\(job.printerType.displayName) jobs can't be converted to PDF."
                    conversionError = initialDetail
                case .styleWriter:
                    let decoded = StyleWriterDecoder().decode(job.data)
                    if !decoded.pages.isEmpty {
                        payloadKind = "pdf"
                        payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                        initialFormat = "Converting..."
                        initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                    } else {
                        payloadKind = "error"
                        payloadData = Data()
                        initialFormat = "Error"
                        initialDetail = "StyleWriter job could not be converted to PDF."
                        conversionError = initialDetail
                    }
                }

                let record = ReceivedPrintJobRecord(
                    id: job.id,
                    title: title,
                    fromAddress: from,
                    byteCount: job.data.count,
                    receivedAt: job.receivedAt,
                    format: initialFormat,
                    detail: initialDetail,
                    outputPath: nil,
                    transport: .pap,
                    printerType: job.printerType
                )

                await MainActor.run { [weak self] in
                    self?.recordReceivedJob(record)
                    if conversionError == nil {
                        let metaJSON = Self.encodeMetaJSON(PrintJobBridgeMeta(
                            jobID: job.id.uuidString,
                            printerName: job.printerName,
                            printerType: job.printerType.rawValue,
                            documentTitle: title,
                            suggestedFilename: suggestedFilename,
                            fromAddress: from,
                            payloadKind: payloadKind
                        ))
                        WASIAssetRegistry.notifyPrintJobReceived(metaJSON: metaJSON, data: payloadData)
                    }
                }
            }

            // Inside AppleTalk Ch. 10 pp. 10-4–10-20: bind each configured printer on a distinct
            // SLS socket on `WASIVirtualEnvironment.node` and register its NBP entity on NIS socket 2.
            let server = PAPMultiPrinterServer(
                source: WASIVirtualEnvironment.node,
                interface: "wasm0",
                configurations: printers,
                onJobReceived: jobCallback
            )
            run.onStop { await server.stop() }
            try await server.start()
            try run.checkWanted()
            hosted = server
            showPrinters(printers) { await Self.snapshot(of: server) }
        }

        showStarted()
        guard let hosted else { return await run.untilStopped() }
        await run.poll { await Self.snapshot(of: hosted) } show: { showNetworks($0) }
    }

    private static func snapshot(of server: PAPMultiPrinterServer) async -> PrinterServers.Snapshot {
        let printers = await server.listeningPrinters
        return PrinterServers.Snapshot(networks: printers.first.map { printer in
            [AppleTalkServedNetwork(interface: printer.interface, address: AppleTalkAddress(
                network: printer.address.network, node: printer.address.node, socket: 0
            ))]
        } ?? [], printers: printers)
    }

    func startEnabledPrintServices(on networks: AppleTalkNetworks) {
        _ = networks
        if canStartVirtualPrinters && !isRunning && !isStarting {
            start(on: networks)
        }
    }

    func startAirPrintBridge(on networks: AppleTalkNetworks, allowEphemeralPort: Bool = false) {
        _ = (networks, allowEphemeralPort)
        airPrintErrorMessage = "AirPrint Bridge requires the native macOS or Linux desktop app."
    }

    func refreshAirPrintPrinters(on networks: AppleTalkNetworks) {
        _ = networks
    }
}

#endif
