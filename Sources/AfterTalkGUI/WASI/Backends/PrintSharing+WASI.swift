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
        wasiAppState?.openPrintersWindow()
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

private final class WASIPrintSharingRuntime {
    var lprServer: WASILPRServer?
}

extension PrintSharingService {
    private var wasiRuntime: WASIPrintSharingRuntime {
        if let existing = platformRuntime as? WASIPrintSharingRuntime { return existing }
        let created = WASIPrintSharingRuntime()
        platformRuntime = created
        return created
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

    /// Starts real AppleTalk PAP virtual printer(s) (`PAPMultiPrinterServer` / `PAPServer`)
    /// directly on `WASIVirtualEnvironment.node` (`wasm0`), registering `<PrinterName>:<NBPType>@*`
    /// on the node's Names Information Socket (DDP socket 2; *Inside AppleTalk, 2nd Ed.*
    /// Ch. 7 pp. 7-9–7-18, Ch. 10 pp. 10-4–10-20, Ch. 14 pp. 14-7–14-33).
    ///
    /// Received LaserWriter PostScript jobs are handed to the browser host via
    /// `aftertalk_print_job_received` for lazy-loaded Ghostscript WASM conversion to PDF;
    /// ImageWriter II/LQ and HP DeskWriter jobs are decoded in pure Swift to PDF 1.4 before
    /// delivery to the same browser PDF download/cache pipeline.
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let selectedTypes = enabledPrinterTypes
        let lprEnabled = enableLPR
        guard !selectedTypes.isEmpty || lprEnabled else {
            errorMessage = "Enable at least one virtual AppleTalk printer type or LPR (TCP/IP)."
            return
        }

        let requestedLPRPort: UInt16
        if lprEnabled {
            if let parsed = parsedLPRPort {
                requestedLPRPort = parsed
            } else if allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                requestedLPRPort = LPRConstants.defaultPort
            } else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
        } else {
            requestedLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { $0 == "wasm0" }
        let interfaceName = validInterfaces.first ?? "wasm0"
        selectedInterface = interfaceName
        // Browser print server always delivers converted PDFs to the user.
        destinationKind = PrintDestinationKind.savePDF.rawValue
        if outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outputDirectory = "/Downloads/AfterTalk Prints"
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseName = cleanName.isEmpty ? PrintServerServiceConfiguration.Defaults.printerName : cleanName
        let serviceConfig = PrintServerServiceConfiguration(
            printerName: effectiveBaseName,
            printerTypes: selectedTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: lprEnabled,
            lprOnly: selectedTypes.isEmpty && lprEnabled,
            lprBindHost: "10.0.2.1",
            lprPort: requestedLPRPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let papConfigs = serviceConfig.buildPAPConfigurations()
        let greenBar = imageWriterGreenBar
        let runtime = wasiRuntime

        isStarting = true
        statusMessage = selectedTypes.isEmpty
            ? "Starting LPR server on 10.0.2.1:\(requestedLPRPort)..."
            : "Starting virtual printer(s) on \(interfaceName)..."

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolver = self.peerNameResolver
            var activePAP: PAPMultiPrinterServer?
            var activeLPR: WASILPRServer?

            do {
                if lprEnabled {
                    let lprCallback: @Sendable (LPRReceivedJob) async -> Void = { [weak self] job in
                        let title = job.title
                        let suggestedFilename = Self.makeSafePDFFilename(title: title, printerName: effectiveBaseName)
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
                                printerName: effectiveBaseName,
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
                        printerName: effectiveBaseName,
                        port: requestedLPRPort,
                        onJobReceived: lprCallback
                    )
                    let boundPort = try await lpr.start()
                    activeLPR = lpr
                    runtime.lprServer = lpr
                    self.boundLPRPort = boundPort
                    self.boundLPRAddress = "10.0.2.1:\(boundPort)"
                }

                if !papConfigs.isEmpty {
                    // Ensure AfterTalk's EtherTalk Phase 2 node has completed AARP address acquisition
                    // before opening PAP Session Listening Sockets and registering NBP names.
                    _ = try await WASIVirtualEnvironment.node.start()
                    guard !Task.isCancelled else { throw CancellationError() }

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
                    let multi = PAPMultiPrinterServer(
                        node: WASIVirtualEnvironment.node,
                        configurations: papConfigs,
                        onJobReceived: jobCallback
                    )
                    self.multiServer = multi
                    let boundList = try await multi.start()
                    activePAP = multi

                    self.boundInterface = interfaceName
                    if let first = boundList.first {
                        self.boundAddress = "\(first.address.network).\(first.address.node)"
                    }
                    self.activePrinterSummary = boundList.map(\.printerType.displayName).joined(separator: ", ")
                }

                self.isStarting = false
                self.isRunning = true
                if !self.activePrinterSummary.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(interfaceName) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing LPR on \(self.boundLPRAddress)"
                } else {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(interfaceName) (\(self.boundAddress))"
                }

                while !Task.isCancelled && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = error.localizedDescription
            }

            await activeLPR?.stop()
            await activePAP?.stop()
            if runtime.lprServer === activeLPR {
                runtime.lprServer = nil
            }
            self.multiServer = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundLPRAddress = ""
            self.boundLPRPort = 0
            self.activePrinterSummary = ""
            if self.errorMessage.isEmpty {
                self.statusMessage = "Virtual printers are off."
            } else {
                self.statusMessage = "Virtual printers stopped."
            }
        }
    }

    /// Stops all active virtual PAP printers and virtual LPR TCP server and releases
    /// their SLS sockets, NBP registrations, and virtual TCP port.
    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let runtime = platformRuntime as? WASIPrintSharingRuntime
        let activeLPR = runtime?.lprServer
        guard isRunning || isStarting || multiServer != nil || activeLPR != nil else {
            statusMessage = "Virtual printers are off."
            return
        }
        statusMessage = "Stopping virtual printers..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = multiServer
        multiServer = nil
        runtime?.lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if activePAP != nil || activeLPR != nil {
            Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
    }

    func startEnabledPrintServices(availableInterfaces: [String], useXPC: Bool = false) {
        if canStartVirtualPrinters(availableInterfaces: availableInterfaces) && !isRunning && !isStarting {
            start(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
    }

    func stopAllPrintServices(persistStop: Bool = true) {
        stop(persistStop: persistStop)
        stopAirPrintBridge(persistStop: persistStop)
    }

    func startAirPrintBridge(
        availableInterfaces: [String],
        useXPC: Bool = false,
        allowEphemeralPort: Bool = false
    ) {
        _ = (availableInterfaces, useXPC, allowEphemeralPort)
        airPrintErrorMessage = "AirPrint Bridge requires the native macOS or Linux desktop app."
    }

    func stopAirPrintBridge(persistStop: Bool = true) {
        if persistStop {
            autoStartAirPrint = false
            persistConfig()
        }
        isAirPrintRunning = false
        isAirPrintStarting = false
        airPrintBoundAddress = ""
        airPrintBoundPort = 0
        airPrintStatusMessage = "AirPrint Bridge is off."
    }

    func refreshAirPrintPrinters(availableInterfaces: [String], useXPC: Bool = false) {
        _ = (availableInterfaces, useXPC)
    }
}

#endif
