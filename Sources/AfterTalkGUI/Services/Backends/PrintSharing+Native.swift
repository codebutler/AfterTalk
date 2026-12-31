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

extension PrintSharingService {
    static let startsAgainAtLaunch = true
    /// Lets the system choose the port.
    static let ephemeralLPRPort: UInt16 = 0

    var lprServer: LPRServer? { platformRuntime as? LPRServer }
    var airPrintBridge: AirPrintBridge? { airPrintRuntime as? AirPrintBridge }

    static func usableInterfaces(_ available: [String]) -> [String] {
        available.filter { !$0.isEmpty && $0 != "(none)" }
    }

    /// Checks that jobs have somewhere to go.
    func prepareOutput() throws {
        guard currentOutputMode == nil else { return }
        throw StartProblem(
            PrintDestinationKind(rawValue: destinationKind) == .cupsPrinter
                ? "Select a local CUPS printer before starting virtual printers."
                : "Choose an output folder before starting virtual printers."
        )
    }

    /// Runs the LPR server and the AppleTalk printers until the service is stopped.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: PrintServerServiceConfiguration,
        interface: String,
        useXPC: Bool
    ) async throws {
        guard let outputMode = currentOutputMode else { return }

        if configuration.enableLPR {
            let lpr = LPRServer(
                configuration: configuration.buildLPRConfiguration(),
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
            run.onStop { await lpr.stop() }
            let port = try await lpr.start()
            try run.checkWanted()
            showLPR(lpr, host: LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1", port: port)
        }

        let printers = configuration.buildPAPConfigurations()
        if !interface.isEmpty && !printers.isEmpty {
            let resolver = peerNameResolver
            let processingOptions = configuration.processingOptions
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

            let server = try makePrinterServer(
                run, configurations: printers, interface: interface, useXPC: useXPC, onJobReceived: jobCallback
            )
            run.onStop { await server.stop() }
            let bound = try await server.start()
            try run.checkWanted()
            showPrinters(server, bound: bound, interface: interface)

            let peerPrinting = Task {
                await PAPMultiPrinterServer.servePeers(configurations: printers, onJobReceived: jobCallback)
            }
            run.onStop {
                peerPrinting.cancel()
                await peerPrinting.value
            }
        }

        showStarted()
        await run.untilStopped()
    }

    /// The printers on one AppleTalk connection, or on one per printer when the macOS helper opens them.
    private func makePrinterServer(
        _ run: ServiceRunner.Run,
        configurations: [PAPServerConfiguration],
        interface: String,
        useXPC: Bool,
        onJobReceived: @escaping @Sendable (PAPReceivedJob) async -> Void
    ) throws -> PAPMultiPrinterServer {
        let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interface)
        if let makePerSocketIO = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: transport,
            mode: RuntimeMode(useXPC: useXPC)
        ) {
            return PAPMultiPrinterServer(
                interface: interface,
                configurations: configurations,
                makeIO: makePerSocketIO,
                onJobReceived: onJobReceived
            )
        }
        let io = try AppleTalkDatagramOpener.make(transport: transport, isServerNode: true).io
        run.onStop { await io.close() }
        return PAPMultiPrinterServer(
            io: io,
            interface: interface,
            ownsIO: true,
            configurations: configurations,
            onJobReceived: onJobReceived
        )
    }

    func startEnabledPrintServices(availableInterfaces: [String], useXPC: Bool = false) {
        if canStartVirtualPrinters(availableInterfaces: availableInterfaces) && !isRunning && !isStarting {
            start(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
        if canStartAirPrintBridge(availableInterfaces: availableInterfaces) && !isAirPrintRunning && !isAirPrintStarting {
            startAirPrintBridge(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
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

        if !allowEphemeralPort {
            autoStartAirPrint = true
        }
        persistConfig()

        isAirPrintStarting = true
        airPrintStatusMessage = "Starting AirPrint Bridge on :\(effectivePort)..."
        airPrintRunner.start { [self] run in
            let built = try PlatformBridge.makeAppleTalkIO(interface: interfaceName, useXPC: useXPC, replySocket: 0x24)
            let io = built.io
            run.onStop { await io.close() }
            try await io.open(interface: built.openSpec, promiscuous: true)
            try run.checkWanted()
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
            run.onStop { await bridge.stop() }
            let port = try await bridge.start()
            let host = await bridge.advertisedHost
            try run.checkWanted()
            airPrintRuntime = bridge
            airPrintBoundPort = port
            airPrintBoundAddress = "\(host):\(port)"
            isAirPrintStarting = false
            isAirPrintRunning = true
            let printers = PlatinumForm.plural(bridgeConfig.activePrinters.count, "printer")
            airPrintStatusMessage = "Listening on \(airPrintBoundAddress), \(printers)"
                + (bridgeConfig.enableBonjour ? ", Bonjour _ipp._tcp" : "")
            await run.untilStopped()
        } ended: { [self] error in
            showAirPrintStopped()
            if let error {
                airPrintErrorMessage = PlatinumForm.friendlyError(error)
            }
            airPrintStatusMessage = airPrintErrorMessage.isEmpty ? "AirPrint Bridge is off." : "AirPrint Bridge stopped."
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
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isScanningAirPrintPrinters = false }
            do {
                let io = try PlatformBridge.makeAppleTalkIO(interface: interfaceName, useXPC: useXPC, replySocket: 0x25).io
                let discovered = try await withAppleTalkClient(io, interface: interfaceName, replySocket: 0x25) {
                    try await AirPrintBridge.discoverAppleTalkPrinters(with: $0, zone: scanZone, timeout: .seconds(2))
                }
                let servers: [DiscoveredServer] = discovered.compactMap { item in
                    guard let addr = try? AddressParser.parseAddress(item.address) else { return nil }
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
