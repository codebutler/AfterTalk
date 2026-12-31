// PrintSharing+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `PrintSharingService` (matched by `WASI/Backends/PrintSharing+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPSession
import AppleTalkCore
import AirPrintBridge
import Logging
import PAPProtocol
import Shared

// MARK: - PrintSharingService Native Backend

private final class PrintSharingNativeState {
    var lprServer: LPRServer?
    var airPrintBridge: AirPrintBridge?
    var airPrintTask: Task<Void, Never>?
    var airPrintScanTask: Task<Void, Never>?
}

extension PrintSharingService {
    private var nativeState: PrintSharingNativeState {
        if let existing = platformRuntime as? PrintSharingNativeState { return existing }
        let created = PrintSharingNativeState()
        platformRuntime = created
        return created
    }

    var lprServer: LPRServer? {
        get { nativeState.lprServer }
        set { nativeState.lprServer = newValue }
    }

    var airPrintBridge: AirPrintBridge? {
        get { nativeState.airPrintBridge }
        set { nativeState.airPrintBridge = newValue }
    }

    var airPrintTask: Task<Void, Never>? {
        get { nativeState.airPrintTask }
        set { nativeState.airPrintTask = newValue }
    }

    var airPrintScanTask: Task<Void, Never>? {
        get { nativeState.airPrintScanTask }
        set { nativeState.airPrintScanTask = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard let outputMode = currentOutputMode else {
            let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
            if kind == .cupsPrinter {
                errorMessage = "Select a local CUPS printer before starting virtual printers."
            } else {
                errorMessage = "Choose an output folder before starting virtual printers."
            }
            return
        }

        let selectedTypes = enabledPrinterTypes
        let lprEnabled = enableLPR
        guard !selectedTypes.isEmpty || lprEnabled else {
            errorMessage = "Enable at least one virtual AppleTalk printer type or LPR."
            return
        }

        let effectiveLPRPort: UInt16
        if lprEnabled {
            if let port = parsedLPRPort {
                effectiveLPRPort = port
            } else if allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveLPRPort = 0
            } else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
        } else {
            effectiveLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if !selectedTypes.isEmpty && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if !selectedTypes.isEmpty, let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
            useAppleTalk = true
        } else if lprEnabled {
            interfaceName = ""
            useAppleTalk = false
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseName = cleanName.isEmpty ? "AfterTalk" : cleanName
        let serviceConfig = PrintServerServiceConfiguration(
            printerName: effectiveBaseName,
            printerTypes: selectedTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: lprEnabled,
            lprOnly: !useAppleTalk && lprEnabled,
            lprBindHost: lprBindHost,
            lprPort: effectiveLPRPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let processingOptions = serviceConfig.processingOptions
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        let papConfigs = serviceConfig.buildPAPConfigurations()
        let lprConfig = serviceConfig.buildLPRConfiguration()

        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "LPR (TCP/IP)"
        isStarting = true
        statusMessage = "Starting virtual printer(s) on \(ifaceLabel)..."

        // Prepare shared IO or XPC per-socket factory
        enum PAPTransportSetup {
            case none
            case sharedIO(any AppleTalkDatagramIO)
            case xpcFactory
        }

        let papSetup: PAPTransportSetup
        if useAppleTalk && !papConfigs.isEmpty {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                #if os(macOS)
                if case .etherTalk = transport, useXPC {
                    papSetup = .xpcFactory
                } else {
                    papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                        transport: transport,
                        mode: .standalone,
                        isServerNode: true
                    ).io)
                }
                #else
                _ = useXPC
                papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    isServerNode: true
                ).io)
                #endif
            } catch {
                isStarting = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            papSetup = .none
        }

        printRunToken &+= 1
        let myToken = printRunToken
        let priorStop = pendingStopTask

        serverTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.printRunToken == myToken, !Task.isCancelled else {
                if case .sharedIO(let io) = papSetup { await io.close() }
                return
            }
            let resolver = self.peerNameResolver

            var activePAP: PAPMultiPrinterServer?
            var activeLPR: LPRServer?

            do {
                if lprEnabled {
                    let lpr = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { [weak self] job in
                            let record: ReceivedPrintJobRecord
                            do {
                                let result = try await PrintOutputBackend.processAsync(job: job, mode: outputMode)
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: result.format,
                                    detail: result.detail,
                                    outputPath: result.outputURL?.path,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            } catch {
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: "Error",
                                    detail: "\(error)",
                                    outputPath: nil,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            }
                            await MainActor.run { [weak self] in
                                self?.recordReceivedJob(record)
                            }
                        }
                    )
                    let boundPort = try await lpr.start()
                    activeLPR = lpr
                    guard self.printRunToken == myToken, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    self.lprServer = lpr
                    self.boundLPRPort = boundPort
                    let hostIP = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    self.boundLPRAddress = "\(hostIP):\(boundPort)"
                }

                let jobCallback: @Sendable (PAPReceivedJob) async -> Void = { [weak self] job in
                    let title = job.metadata.title ?? "\(job.printerType.displayName) Job"
                    let peerName = await resolver?(job.sourceAddress)
                    let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                    let record: ReceivedPrintJobRecord
                    do {
                        let result = try await PrintOutputBackend.processAsync(
                            job: job,
                            mode: outputMode,
                            options: processingOptions
                        )
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: result.format,
                            detail: result.detail,
                            outputPath: result.outputURL?.path,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    } catch {
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: "Error",
                            detail: "\(error)",
                            outputPath: nil,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    }
                    await MainActor.run { [weak self] in
                        self?.recordReceivedJob(record)
                    }
                }

                let multi: PAPMultiPrinterServer?
                switch papSetup {
                case .none:
                    multi = nil
                case .sharedIO(let io):
                    multi = PAPMultiPrinterServer(
                        io: io,
                        interface: interfaceName,
                        ownsIO: true,
                        configurations: papConfigs,
                        onJobReceived: jobCallback
                    )
                case .xpcFactory:
                    #if os(macOS)
                    multi = PAPMultiPrinterServer(
                        interface: interfaceName,
                        configurations: papConfigs,
                        makeIO: { socket in XPCDDPDatagramIO(socket: socket) },
                        onJobReceived: jobCallback
                    )
                    #else
                    multi = nil
                    #endif
                }

                if let multi {
                    self.multiServer = multi
                    let boundList = try await multi.start()
                    activePAP = multi
                    guard self.printRunToken == myToken, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    self.boundInterface = interfaceName
                    if let first = boundList.first {
                        self.boundAddress = "\(first.address.network).\(first.address.node)"
                    }
                    self.activePrinterSummary = boundList.map(\.printerType.displayName).joined(separator: ", ")
                }

                guard self.printRunToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.isStarting = false
                self.isRunning = true
                if !self.activePrinterSummary.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing LPR on \(self.boundLPRAddress)"
                } else {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) (\(self.boundAddress))"
                }

                while !Task.isCancelled && self.printRunToken == myToken && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch let lprError as LPRServerError {
                if self.printRunToken == myToken {
                    self.errorMessage = lprError.localizedDescription
                }
            } catch {
                if self.printRunToken == myToken {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await activeLPR?.stop()
            await activePAP?.stop()
            guard self.printRunToken == myToken else { return }
            self.lprServer = nil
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

    func stop(persistStop: Bool = true) {
        printRunToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || multiServer != nil || lprServer != nil else {
            statusMessage = "Virtual printers are off."
            return
        }
        statusMessage = "Stopping virtual printers..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = multiServer
        let activeLPR = lprServer
        multiServer = nil
        lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if activePAP != nil || activeLPR != nil {
            pendingStopTask = Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
    }

    func startEnabledPrintServices(availableInterfaces: [String], useXPC: Bool = false) {
        if canStartVirtualPrinters(availableInterfaces: availableInterfaces) && !isRunning && !isStarting {
            start(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
        if canStartAirPrintBridge(availableInterfaces: availableInterfaces) && !isAirPrintRunning && !isAirPrintStarting {
            startAirPrintBridge(availableInterfaces: availableInterfaces, useXPC: useXPC)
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
        guard !isAirPrintRunning, !isAirPrintStarting else { return }
        airPrintErrorMessage = ""

        let activePrinters = sharedAirPrintPrinters
        guard !activePrinters.isEmpty else {
            airPrintErrorMessage = "Select at least one AppleTalk printer to share via AirPrint."
            return
        }

        let effectivePort: UInt16
        if let parsed = parsedAirPrintPort {
            effectivePort = parsed
        } else if allowEphemeralPort && airPrintPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            effectivePort = 0
        } else {
            airPrintErrorMessage = "Enter a valid AirPrint IPP TCP port (1–65535)."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !airPrintInterface.isEmpty && validInterfaces.contains(airPrintInterface) {
            interfaceName = airPrintInterface
        } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            airPrintInterface = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            airPrintInterface = first
        } else {
            airPrintErrorMessage = "No active AppleTalk network interface is available."
            return
        }

        let bridgeConfig: AirPrintBridgeConfiguration
        do {
            bridgeConfig = try AirPrintBridgeConfiguration.build(
                bindHost: airPrintBindHost,
                port: effectivePort,
                enableBonjour: airPrintEnableBonjour,
                zone: airPrintZone,
                printers: activePrinters
            )
        } catch {
            airPrintErrorMessage = error.localizedDescription
            return
        }

        let io: any AppleTalkDatagramIO
        do {
            let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
            #if os(macOS)
            if case .etherTalk = transport, useXPC {
                io = XPCDDPDatagramIO(socket: 0x24)
            } else {
                io = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    replySocket: 0x24,
                    isServerNode: false
                ).io
            }
            #else
            _ = useXPC
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: .standalone,
                replySocket: 0x24,
                isServerNode: false
            ).io
            #endif
        } catch {
            airPrintErrorMessage = error.localizedDescription
            return
        }

        if !allowEphemeralPort {
            autoStartAirPrint = true
        }
        persistConfig()

        airPrintRunToken &+= 1
        let myToken = airPrintRunToken
        let priorStop = pendingAirPrintStopTask
        isAirPrintStarting = true
        airPrintStatusMessage = "Starting AirPrint Bridge on :\(effectivePort)..."

        airPrintTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.airPrintRunToken == myToken, !Task.isCancelled else {
                await io.close()
                return
            }

            let bridge = AirPrintBridge(
                configuration: bridgeConfig,
                io: io,
                interface: interfaceName,
                ownsIO: true,
                replySocket: 0x24,
                onJobEvent: { [weak self] event in
                    await MainActor.run { [weak self] in
                        self?.recordOrUpdateAirPrintJob(event)
                    }
                }
            )
            self.airPrintBridge = bridge

            do {
                let boundPort = try await bridge.start()
                let advertisedHost = await bridge.advertisedHost
                guard self.airPrintRunToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.airPrintBoundPort = boundPort
                self.airPrintBoundAddress = "\(advertisedHost):\(boundPort)"
                self.isAirPrintStarting = false
                self.isAirPrintRunning = true
                let bonjourLabel = bridgeConfig.enableBonjour ? ", Bonjour _ipp._tcp" : ""
                self.airPrintStatusMessage = "Listening on \(self.airPrintBoundAddress), \(PlatinumForm.plural(bridgeConfig.activePrinters.count, "printer"))\(bonjourLabel)"

                while !Task.isCancelled && self.airPrintRunToken == myToken && self.isAirPrintRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.airPrintRunToken == myToken {
                    self.airPrintErrorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await bridge.stop()
            guard self.airPrintRunToken == myToken else { return }
            if self.airPrintBridge === bridge {
                self.airPrintBridge = nil
            }
            self.isAirPrintStarting = false
            self.isAirPrintRunning = false
            self.airPrintBoundAddress = ""
            self.airPrintBoundPort = 0
            self.airPrintStatusMessage = self.airPrintErrorMessage.isEmpty
                ? "AirPrint Bridge is off."
                : "AirPrint Bridge stopped."
        }
    }

    func stopAirPrintBridge(persistStop: Bool = true) {
        airPrintRunToken &+= 1
        if persistStop {
            autoStartAirPrint = false
            persistConfig()
        }
        guard isAirPrintRunning || isAirPrintStarting || airPrintBridge != nil || airPrintTask != nil else {
            airPrintStatusMessage = "AirPrint Bridge is off."
            return
        }
        airPrintStatusMessage = "Stopping AirPrint Bridge..."
        isAirPrintRunning = false
        isAirPrintStarting = false
        airPrintTask?.cancel()
        airPrintTask = nil
        let active = airPrintBridge
        airPrintBridge = nil
        airPrintBoundAddress = ""
        airPrintBoundPort = 0
        if let active {
            pendingAirPrintStopTask = Task {
                await active.stop()
            }
        }
    }

    func refreshAirPrintPrinters(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isScanningAirPrintPrinters else { return }
        airPrintErrorMessage = ""

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !airPrintInterface.isEmpty && validInterfaces.contains(airPrintInterface) {
            interfaceName = airPrintInterface
        } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
        } else {
            airPrintErrorMessage = "No active AppleTalk network interface is available to scan."
            return
        }

        let scanZone = airPrintZone
        isScanningAirPrintPrinters = true
        airPrintScanTask?.cancel()
        airPrintScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isScanningAirPrintPrinters = false }
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                let io: any AppleTalkDatagramIO
                #if os(macOS)
                if case .etherTalk = transport, useXPC {
                    io = XPCDDPDatagramIO(socket: 0x25)
                } else {
                    io = try AppleTalkDatagramOpener.make(
                        transport: transport,
                        mode: .standalone,
                        replySocket: 0x25,
                        isServerNode: false
                    ).io
                }
                #else
                _ = useXPC
                io = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    replySocket: 0x25,
                    isServerNode: false
                ).io
                #endif
                defer {
                    Task { await io.close() }
                }
                let discovered = try await AirPrintBridge.discoverAppleTalkPrinters(
                    io: io,
                    interface: interfaceName,
                    zone: scanZone,
                    replySocket: 0x25,
                    timeout: .seconds(2)
                )
                let servers: [DiscoveredServer] = discovered.compactMap { item in
                    guard let addr = try? AppleTalkAddressParser.parse(item.address) else { return nil }
                    return DiscoveredServer(
                        object: item.displayName,
                        type: item.printerType.nbpType,
                        zone: item.zone,
                        network: addr.network,
                        node: addr.node,
                        socket: addr.socket,
                        interface: interfaceName
                    )
                }
                self.mergeDiscoveredPrinters(servers)
            } catch is CancellationError {
                // Cancelled
            } catch {
                self.airPrintErrorMessage = PlatinumForm.friendlyError(error)
            }
        }
    }
}

#endif
