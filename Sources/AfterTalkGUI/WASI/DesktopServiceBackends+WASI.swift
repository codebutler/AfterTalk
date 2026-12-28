// DesktopServiceBackends+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly implementations of desktop transport factories and local
// host daemon lifecycle hooks. Isolating these in a single platform-boundary file
// keeps all shared `Services/*.swift` classes 100% free of `#if os(WASI)` guards.

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import ARAPServer
import AfterTalkClient
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import AppleTalkRouter
import MacIPGateway
import PAPProtocol
import PPCToolbox
import RetroProxy
import Shared
import TimbuktuProtocol
import TimeServer
import Utilities

// MARK: - PlatformBridge Transport Helpers (WASI)

extension PlatformBridge {
    nonisolated static func evaluateTCPServerUAMCompatibility(
        supportedUAMs: [String]
    ) -> (compatible: Bool, reason: String?) {
        _ = supportedUAMs
        return (true, nil)
    }

    nonisolated static func makeOptionalAppleTalkDatagramIO(
        interface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        _ = (interface, useXPC)
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        _ = (spec, preferredNode)
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: socket)
    }

    /// Opens a live multiplexed DDP socket on `WASIVirtualEnvironment.node` (`wasm0`), ensuring
    /// the virtual EtherTalk Phase 2 node has completed AARP address acquisition and returning
    /// the dynamically bound socket address (honoring `replySocket == 0` dynamic allocation).
    private nonisolated static func openWASINodeDatagramIO(
        interface: String,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let nodeAddr = try await WASIVirtualEnvironment.node.start()
        let preferred: UInt8? = replySocket == 0 ? nil : replySocket
        let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: preferred)
        try await io.open(interface: interface, promiscuous: true)
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: effectiveSocket
            )
        } else {
            localAddr = AppleTalkAddress(
                network: nodeAddr.network,
                node: nodeAddr.node,
                socket: replySocket
            )
        }
        return (io, localAddr)
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw AppleScriptError.transportError(
                message: "Remote AppleScript over \(effective) requires the native desktop app; AppleTalk targets on wasm0 work directly in the browser."
            )
        }
        return try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        _ = (path, unwrapArchives)
        throw ANAClientError.sessionClosed
    }

    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        _ = timeout
        return nil
    }

    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        _ = (host, port, timeout)
        return nil
    }

    nonisolated static func connectANAUDP(
        host: String,
        port: UInt16,
        name: String,
        username: String,
        password: String,
        adminName: String,
        requestTimeout: Duration
    ) async throws -> ANASession {
        _ = (host, port, name, username, password, adminName, requestTimeout)
        throw ANAClientError.sessionClosed
    }

    nonisolated static func makeANADatagramIO(
        interface: String,
        useHelper: Bool,
        localSocket: UInt8
    ) throws -> (io: any AppleTalkDatagramIO, openSpec: String, displayIface: String) {
        _ = useHelper
        let effective = interface.isEmpty ? "wasm0" : interface
        guard effective == "wasm0" else {
            throw ANAClientError.transportError("Desktop app required for \(effective).")
        }
        return (WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: localSocket), effective, effective)
    }

    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        _ = (host, port)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        _ = (host, port, targetPort, auth)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        _ = (host, port, targetPort, auth, event)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw PPCError.protocolError("Program Linking over \(effective) requires the native desktop app.")
        }
        let opened = try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
        return (opened.io, opened.localAddress)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        guard interfaces.isEmpty || interfaces.contains("wasm0") else {
            return []
        }
        let targetZone = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        do {
            _ = try await WASIVirtualEnvironment.node.start()
            return try await TimbuktuClient.discoverHosts(
                on: WASIVirtualEnvironment.node,
                zone: targetZone,
                interface: "wasm0",
                timeout: .seconds(1)
            )
        } catch {
            return []
        }
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip:
            throw NSError(
                domain: "TimbuktuService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Timbuktu over TCP/IP requires the native desktop app; AppleTalk Timbuktu hosts work directly in the browser."]
            )
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? "wasm0" : endpoint.interface
            guard iface == "wasm0" else {
                throw NSError(
                    domain: "TimbuktuService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Timbuktu on \(iface) requires the native desktop app."]
                )
            }
            _ = try await WASIVirtualEnvironment.node.start()
            let provider = TimbuktuAppleTalkTransportProvider(
                node: WASIVirtualEnvironment.node,
                hostAddress: addr
            )
            // Keep the shared virtual EtherTalk Phase 2 node alive across sessions;
            // `TimbuktuAppleTalkTransportProvider` owns and closes its per-call sockets.
            return (provider, {})
        }
    }
}

// MARK: - RetroProxyService WASI Backend

extension RetroProxyService {
    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) { _ = cfg }
    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async { _ = cfg }

    func startHTTPProxy(allowEphemeralPort: Bool = false) {
        _ = allowEphemeralPort
        httpErrorMessage = "Retro HTTP Proxy requires the native desktop app."
    }

    func stopHTTPProxy(persistStop: Bool = true) {
        _ = persistStop
        isHTTPRunning = false
        isHTTPStarting = false
        httpStatusMessage = "HTTP Proxy is off."
    }

    func startTLSBridge() {
        tlsErrorMessage = "TLS Bridge requires the native desktop app."
    }

    func stopTLSBridge(persistStop: Bool = true) {
        _ = persistStop
        isTLSRunning = false
        isTLSStarting = false
        tlsStatusMessage = "TLS Bridge is off."
    }
}

// MARK: - ARAPSharingService WASI Backend

extension ARAPSharingService {
    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        _ = (attachedRouter, allowEphemeralPort)
        errorMessage = "Dial-In Server requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isStarting = false
        isRunning = false
        snapshot = .stopped
        statusMessage = "Dial-In Server is off."
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        _ = (id, message)
        return false
    }
}

// MARK: - TimeServerService WASI Backend

extension TimeServerService {
    /// Starts the genuine AppleTalk ATP `TimeLordServer` (`<name>:TimeLord@<zone>`) on
    /// `WASIVirtualEnvironment.node` (`wasm0`), registering via NBP on DDP socket 2 and
    /// serving live Classic Mac `TL_GETTIME` requests (*Inside AppleTalk, 2nd Ed.* Ch. 7 & Ch. 9).
    /// UDP SNTP/NTP is skipped in WASI because browsers cannot bind raw UDP sockets.
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord else {
            errorMessage = "Enable TimeLord over AppleTalk to run Network Time Server in the browser demo."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let effectiveInterface: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            effectiveInterface = selectedInterface
        } else if let first = validInterfaces.first {
            effectiveInterface = first
            selectedInterface = first
        } else {
            effectiveInterface = "wasm0"
            selectedInterface = "wasm0"
        }

        guard effectiveInterface == "wasm0" else {
            errorMessage = "Network Time Server on \(effectiveInterface) requires the native desktop app."
            return
        }

        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: true,
            enableSNTP: false,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: parsedSNTPPort ?? TimeServerServiceConfiguration.Defaults.sntpPort,
            sntpStratum: sntpStratum
        )
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let tlConfig = serviceConfig.buildTimeLordConfiguration()

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                _ = try await WASIVirtualEnvironment.node.start()
            } catch {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Network Time Server stopped."
                return
            }

            let server = TimeLordServer(
                node: WASIVirtualEnvironment.node,
                configuration: tlConfig
            )
            do {
                let bound = try await server.start()
                guard !Task.isCancelled else {
                    await server.stop()
                    return
                }
                self.timeLordServer = server
                self.timeLordRunning = true
                self.timeLordInterface = effectiveInterface
                self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.sntpRunning = false
                self.sntpBoundPort = nil
                self.isStarting = false
                self.isRunning = true
                self.updateStatusSummary()
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            } catch {
                await server.stop()
                self.isStarting = false
                self.isRunning = false
                self.timeLordWarning = PlatinumForm.friendlyError(error)
                self.errorMessage = self.timeLordWarning
                self.statusMessage = "Network Time Server stopped."
                return
            }

            while !Task.isCancelled && self.isRunning && self.timeLordServer === server {
                let snap = await server.snapshot()
                guard self.timeLordServer === server else { break }
                self.applyTimeLordSnapshot(snap)
                try? await Task.sleep(for: .milliseconds(500))
            }

            await server.stop()
            if self.timeLordServer === server {
                self.timeLordServer = nil
                self.isStarting = false
                self.isRunning = false
                self.timeLordRunning = false
                self.timeLordAddress = ""
                self.timeLordInterface = ""
                self.sntpRunning = false
                self.sntpBoundPort = nil
                self.timeLordRequests = 0
                self.sntpRequests = 0
                self.recentSyncs = []
                if self.errorMessage.isEmpty {
                    self.statusMessage = "Network Time Server is off."
                } else {
                    self.statusMessage = "Network Time Server stopped."
                }
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            }
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || timeLordServer != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let tl = timeLordServer
        timeLordServer = nil
        if let tl {
            Task {
                await tl.stop()
                await MainActor.run {
                    WASIVirtualEnvironment.shared.triggerNBPRefresh()
                }
            }
        }

        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
        statusMessage = "Network Time Server is off."
    }

    private func applyTimeLordSnapshot(_ timeLord: TimeLordServerSnapshot) {
        timeLordRequests = timeLord.requestsServed
        sntpRequests = 0

        var rows: [UnifiedTimeSyncRow] = []
        rows.reserveCapacity(timeLord.recentSyncs.count)
        for rec in timeLord.recentSyncs {
            let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
            let detail = rec.context.map { "ATP · \($0.rawValue)" } ?? "ATP · \(timeLord.timeZoneMode.displayName)"
            rows.append(UnifiedTimeSyncRow(
                id: "tl-\(rec.id)",
                protocolLabel: "TimeLord",
                clientLabel: client,
                detailLabel: detail,
                timestamp: rec.timestamp
            ))
        }
        rows.sort { $0.timestamp > $1.timestamp }
        if rows.count > 50 {
            rows.removeLast(rows.count - 50)
        }
        recentSyncs = rows
    }
}

// MARK: - PrintSharingService WASI Backend

extension PrintSharingService {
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

    /// Escapes a string as a JSON literal for the browser print-job metadata bridge.
    private nonisolated static func jsonEscape(_ value: String) -> String {
        var out = "\""
        for ch in value {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if let scalar = ch.unicodeScalars.first, scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.append(ch)
                }
            }
        }
        out += "\""
        return out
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
        _ = (useXPC, allowEphemeralPort)
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let selectedTypes = enabledPrinterTypes
        guard !selectedTypes.isEmpty else {
            if enableLPR {
                errorMessage = "RFC 1179 LPR over TCP requires the native desktop app; enable an AppleTalk printer (e.g. LaserWriter)."
            } else {
                errorMessage = "Enable at least one virtual AppleTalk printer type."
            }
            return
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
            enableLPR: false,
            lprOnly: false,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let papConfigs = serviceConfig.buildPAPConfigurations()
        let greenBar = imageWriterGreenBar

        isStarting = true
        statusMessage = "Starting virtual printer(s) on \(interfaceName)..."

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolver = self.peerNameResolver
            var activePAP: PAPMultiPrinterServer?

            do {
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
                            let metaJSON = "{"
                                + "\"jobID\":\(Self.jsonEscape(job.id.uuidString)),"
                                + "\"printerName\":\(Self.jsonEscape(job.printerName)),"
                                + "\"printerType\":\(Self.jsonEscape(job.printerType.rawValue)),"
                                + "\"documentTitle\":\(Self.jsonEscape(title)),"
                                + "\"suggestedFilename\":\(Self.jsonEscape(suggestedFilename)),"
                                + "\"fromAddress\":\(Self.jsonEscape(from)),"
                                + "\"payloadKind\":\(Self.jsonEscape(payloadKind))"
                                + "}"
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
                self.isStarting = false
                self.isRunning = true
                let summaryNames = boundList.map(\.printerName).joined(separator: ", ")
                self.statusMessage = "Sharing \(summaryNames) on \(interfaceName) (\(self.boundAddress))"

                while !Task.isCancelled && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = error.localizedDescription
            }

            await activePAP?.stop()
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

    /// Stops all active virtual PAP printers on `WASIVirtualEnvironment.node` and releases
    /// their SLS sockets and NBP registrations.
    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || multiServer != nil else {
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
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if let activePAP {
            Task {
                await activePAP.stop()
            }
        }
    }
}

// MARK: - MacIPGatewayService WASI Backend

extension MacIPGatewayService {
    func start(availableInterfaces: [String], useXPC: Bool = false) {
        _ = (availableInterfaces, useXPC)
        errorMessage = "MacIP Gateway requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "MacIP Gateway is off."
    }
}

// MARK: - SLPAFPBrowser WASI Backend

extension SLPAFPBrowser {
    func start() {}

    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        _ = (host, port)
        return SLPProbeOutcome(
            serverName: nil,
            supportedUAMs: [],
            supportedAFPVersions: [],
            serverSignature: nil,
            didParseServerInfo: false
        )
    }
}

// MARK: - ANAAudioController WASI Backend

extension ANAAudioController {
    func stopNativeAudioDevices() {}

    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        _ = (session, config, machineName)
        statusLine = "Live microphone capture requires the native desktop app."
    }

    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        _ = (session, config, source, wavPath, machineName)
        statusLine = "Live two-way intercom requires the native desktop app."
    }
}

// MARK: - FileSharingService WASI Backend

extension FileSharingService {
    func attachLocalFilesystemVolume(
        core: AFPServerCore,
        vol: SharedVolumeConfig,
        vid: UInt16,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        _ = (core, vol, effectiveReadOnly, guestAllowed)
        return vid
    }

    func startNativeFileSharing(
        interfaceName: String,
        useAppleTalk: Bool,
        useXPC: Bool,
        parsedTCPPort: UInt16,
        users: [AFPServerUser],
        net: UInt16,
        node: UInt8,
        name: String,
        allowEphemeralPort: Bool
    ) {
        _ = (interfaceName, useAppleTalk, useXPC, parsedTCPPort, users, net, node, name, allowEphemeralPort)
        errorMessage = "Hosting local filesystem AppleShare volumes requires the native desktop app."
    }
}

// MARK: - NBPBrowseService WASI Backend

extension NBPBrowseService {
    /// Runs live EtherTalk Phase 2 NBP (`=:=@*`) discovery over AfterTalk's real
    /// `AppleTalkNode` (`QueuedFrameDevice`) bridged into the browser's JS L2 switch
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7, pp. 7-9–7-16).
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        _ = (accessMode, helperWorking)
        // Only the virtual EtherTalk Phase 2 interface (`wasm0`) is backed by the browser's
        // JS L2 learning switch; skip desktop-only transports such as `ltoudp://` cleanly.
        guard interface == "wasm0" else {
            setStatus(interface: interface, state: .failed("Desktop app required"), generation: gen)
            return
        }
        let node = WASIVirtualEnvironment.node
        do {
            _ = try await node.start()
            guard !Task.isCancelled && generation == gen else { return }
            setStatus(interface: interface, state: .browsing, generation: gen)

            // Fast initial discovery cadence when the browser LAN boots, then steady 2.5s polls
            // so newly booted Classic Mac emulators appear in Chooser right away.
            let schedule: [Duration] = [.milliseconds(600), .seconds(1), .seconds(2), .milliseconds(2500)]
            var step = 0
            var lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken

            while !Task.isCancelled && generation == gen {
                // Broadcast NBP LkUp (`=:=@*`) on EtherTalk multicast `09:00:07:ff:ff:ff`
                // and collect both intranode registrations and every remote Classic Mac reply.
                let tuples = (try? await node.lookup(
                    object: "=",
                    type: "=",
                    zone: "*",
                    timeout: .milliseconds(900),
                    interval: .milliseconds(450),
                    limit: 128
                )) ?? []
                guard !Task.isCancelled && generation == gen else { break }

                let now = Date()
                let selfAddr = node.address
                var dirty = false
                for tuple in tuples {
                    // In shared virtual LAN demo mode, hide AfterTalk's own locally hosted
                    // AFPServer from its own Chooser AppleShare list (remote Classic Macs on
                    // the virtual L2 switch still discover and mount AfterTalk via NBP), while
                    // preserving locally registered services like `TimeLord` for inspection.
                    if WASIVirtualEnvironment.isVirtualLANMode,
                       let selfAddr,
                       tuple.network == selfAddr.network && tuple.node == selfAddr.node,
                       tuple.type == "AFPServer" {
                        continue
                    }
                    let entity = DiscoveredServer(
                        object: tuple.object,
                        type: tuple.type,
                        zone: tuple.zone,
                        network: tuple.network,
                        node: tuple.node,
                        socket: tuple.socket,
                        interface: interface,
                        lastSeen: now,
                        isUnavailable: false
                    )
                    entriesByInterface[interface, default: [:]][entity.id] = entity
                    dirty = true
                }
                let expired = pruneStaleEntries(for: interface, now: now)
                if dirty || expired {
                    recomputePublished()
                }

                let wait = schedule[min(step, schedule.count - 1)]
                step += 1
                let deadline = ContinuousClock.now + wait
                while ContinuousClock.now < deadline && !Task.isCancelled && generation == gen {
                    if WASIVirtualEnvironment.shared.nbpRefreshToken != lastRefreshToken {
                        lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken
                        step = 0
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            }
        }
    }
}

#endif
