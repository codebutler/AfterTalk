// NetBootSharing+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `NetBootSharingService` (matched by
// `WASI/Backends/NetBootSharing+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPSession
import AppleTalkCore
import NetBootServer

private final class NetBootNativeState {
    var coordinator: NetBootServerCoordinator?
    var serviceTask: Task<Void, Never>?
    var pendingStopTask: Task<Void, Never>?
    var runToken: UInt64 = 0
}

extension NetBootSharingService {
    static let isSupported = true
    static var defaultServerIP: String { NetBootServerCoordinator.detectDefaultServerIP().description }

    static func defaultFolder(_ name: String) -> String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name).path
    }

    private var runtime: NetBootNativeState {
        if let existing = platformRuntime as? NetBootNativeState { return existing }
        let created = NetBootNativeState()
        platformRuntime = created
        return created
    }

    /// Currently running `NetBootServerCoordinator` actor (if active).
    var activeCoordinator: NetBootServerCoordinator? { runtime.coordinator }

    /// Scan `imagesDirectory` for PowerPC `.nbi` sets and `apple2BootDirectory` for Apple II `a2boot` files.
    func rescanImages() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.reloadImages()
        }
    }

    /// Re-scan PowerPC `.nbi` bundles and Apple II `a2boot` files (pushing updates live when running).
    func reloadImages() async -> [NetBootImageSet] {
        let a2Store = A2BootBlockStore.load(
            fromDirectory: resolvedApple2BootDirectoryURL,
            proDOS16BootBlocksOverride: apple2ProDOS16BootBlocksPath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2ProDOS16BootBlocksPath)),
            appleIIeBootBlocksOverride: apple2IIeBootBlocksPath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2IIeBootBlocksPath)),
            proDOS16ImageOverride: apple2ProDOS16ImagePath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2ProDOS16ImagePath))
        )
        self.apple2BootFiles = a2Store.metadata

        if let activeCoordinator {
            let images = await activeCoordinator.reloadImages()
            self.discoveredImages = images
            return images
        }
        let mgr = NetBootImageManager(imagesDirectory: resolvedImagesDirectoryURL)
        let images = await mgr.discoverImages()
        self.discoveredImages = images
        return images
    }

    func start(
        availableInterfaces: [String] = [],
        useXPC: Bool = false,
        allowEphemeralPort: Bool = false
    ) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard enablePowerPCNetBoot || enableApple2 else {
            errorMessage = "Enable PowerPC NetBoot and/or Apple IIgs / IIe NetBoot before starting."
            return
        }

        let expandedDir = Self.expandUserPath(imagesDirectory)
        if enablePowerPCNetBoot {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
                errorMessage = "Images folder does not exist: \(expandedDir)"
                return
            }
        }

        let expandedA2Dir = Self.expandUserPath(
            apple2BootDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? imagesDirectory
                : apple2BootDirectory
        )
        if enableApple2 {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedA2Dir, isDirectory: &isDir), isDir.boolValue else {
                errorMessage = "Apple II boot folder does not exist: \(expandedA2Dir)"
                return
            }
        }

        let tPort: UInt16
        if !enablePowerPCNetBoot {
            tPort = NetBootServerConfiguration.Defaults.tftpPort
        } else if let p = parsedTFTPPort {
            tPort = p
        } else if allowEphemeralPort && tftpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            tPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }

        let bPort: UInt16
        if !enablePowerPCNetBoot {
            bPort = NetBootServerConfiguration.Defaults.bsdpPort
        } else if let p = parsedBSDPPort {
            bPort = p
        } else if allowEphemeralPort && bsdpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            bPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }

        let aPort: UInt16
        if enablePowerPCNetBoot && startAFPServer {
            if let p = parsedAFPPort {
                aPort = p
            } else if allowEphemeralPort && afpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                aPort = 0
            } else {
                errorMessage = "Enter a valid TCP port (1–65535) for AFP."
                return
            }
        } else {
            aPort = NetBootServerConfiguration.Defaults.afpPort
        }

        let reservationSpecs = netBoot1ReservationsText
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let effectiveA2Iface: String = {
            let trimmed = apple2Interface.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return availableInterfaces.first ?? ""
        }()

        let config: NetBootServerConfiguration
        do {
            config = try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: enablePowerPCNetBoot,
                imagesDirectoryPath: enablePowerPCNetBoot ? expandedDir : expandedA2Dir,
                clientsDirectoryPath: clientsDirectory.isEmpty ? nil : clientsDirectory,
                serverIP: serverIPText,
                bindHost: bindHost,
                tftpPort: tPort,
                bsdpPort: bPort,
                startAFPServer: startAFPServer,
                afpPort: aPort,
                serverName: serverName,
                sharedVolumeName: sharedVolumeName,
                shadowVolumeName: shadowVolumeName,
                afpUsername: afpUsername,
                afpPassword: afpPassword,
                defaultShadowSizeBytes: defaultShadowSizeBytes,
                enableNetBoot1: enablePowerPCNetBoot && enableNetBoot1,
                netBoot1IPRange: netBoot1RangeText.isEmpty ? nil : netBoot1RangeText,
                netBoot1Reservations: reservationSpecs,
                netBoot1SubnetMask: netBoot1MaskText,
                netBoot1Router: netBoot1RouterText.isEmpty ? nil : netBoot1RouterText,
                netBoot1DNS: netBoot1DNSText.isEmpty ? nil : netBoot1DNSText,
                netBoot1LeaseSeconds: netBoot1LeaseSeconds,
                enableApple2: enableApple2,
                apple2BootDirectoryPath: expandedA2Dir,
                apple2Interface: effectiveA2Iface,
                apple2ServerName: serverName,
                apple2Zone: apple2Zone,
                apple2Socket: parsedApple2Socket,
                apple2ProDOS16BootBlocksPath: apple2ProDOS16BootBlocksPath.isEmpty ? nil : apple2ProDOS16BootBlocksPath,
                apple2IIeBootBlocksPath: apple2IIeBootBlocksPath.isEmpty ? nil : apple2IIeBootBlocksPath,
                apple2ProDOS16ImagePath: apple2ProDOS16ImagePath.isEmpty ? nil : apple2ProDOS16ImagePath,
                apple2EnableAFP: apple2EnableAFP,
                apple2AFPVolumeDirectoryPath: apple2AFPVolumeDirectory.isEmpty ? nil : apple2AFPVolumeDirectory,
                apple2AFPVolumeName: apple2AFPVolumeName,
                apple2AFPAllowGuest: apple2AFPAllowGuest
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if config.enablePowerPCNetBoot && config.netBoot1.isEnabled && config.netBoot1.ipRange == nil && config.netBoot1.reservations.isEmpty {
            errorMessage = "NetBoot 1.0 BOOTP requires a non-overlapping IP range or MAC=IP reservation."
            return
        }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        isStarting = true
        statusMessage = "Starting NetBoot Server..."

        let shouldUseXPC = useXPC
        let a2BindSocket = config.apple2.socket ?? A2BootConstants.defaultSocket
        let ioFactory: NetBootServerCoordinator.AppleTalkIOFactory = { interface in
            let built = try PlatformBridge.makeAppleTalkIO(
                interface: interface,
                useXPC: shouldUseXPC,
                replySocket: a2BindSocket
            )
            return (built.io, built.openSpec)
        }

        runtime.runToken &+= 1
        let myToken = runtime.runToken
        let priorStop = runtime.pendingStopTask

        runtime.serviceTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runtime.runToken == myToken, !Task.isCancelled else { return }
            let coord = NetBootServerCoordinator(configuration: config, appleTalkIOFactory: ioFactory)
            do {
                let initial = try await coord.start()
                guard self.runtime.runToken == myToken, !Task.isCancelled else {
                    await coord.stop()
                    return
                }
                self.runtime.coordinator = coord
                self.isStarting = false
                self.isRunning = true
                self.applySnapshot(initial)

                while !Task.isCancelled && self.runtime.runToken == myToken && self.isRunning {
                    let snap = await coord.snapshot()
                    guard !Task.isCancelled, self.runtime.runToken == myToken, self.isRunning else { break }
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }

                await coord.stop()
            } catch {
                await coord.stop()
                if self.runtime.runToken == myToken && !Task.isCancelled {
                    self.errorMessage = error.localizedDescription
                }
            }

            guard self.runtime.runToken == myToken else { return }
            self.runtime.coordinator = nil
            self.isStarting = false
            self.isRunning = false
            self.clearConnectionStatus()
            self.statusMessage = self.errorMessage.isEmpty ? "NetBoot Server is off." : "NetBoot Server stopped."
        }
    }

    func stop(persistStop: Bool = true) {
        runtime.runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || runtime.coordinator != nil else {
            statusMessage = "NetBoot Server is off."
            return
        }
        statusMessage = "Stopping NetBoot Server..."
        isRunning = false
        isStarting = false
        let running = runtime.serviceTask
        running?.cancel()
        runtime.serviceTask = nil

        let active = runtime.coordinator
        runtime.coordinator = nil
        // A server stopped while it was still starting is closed by its own task.
        runtime.pendingStopTask = Task {
            await active?.stop()
            await running?.value
        }
        clearConnectionStatus()
    }

    private func applySnapshot(_ snap: NetBootServerSnapshot) {
        discoveredImages = snap.images
        boundTFTPPort = snap.tftp?.boundPort
        boundBSDPPort = snap.bsdp?.boundPort
        boundAFPPort = snap.afpPort
        afpRunning = snap.afpRunning
        afpConnectedClients = snap.afpConnectedClients

        bsdpListCount = snap.bsdp?.bsdpListCount ?? 0
        bsdpSelectCount = snap.bsdp?.bsdpSelectCount ?? 0
        netBoot1Count = snap.bsdp?.netBoot1Count ?? 0
        tftpTransfersCompleted = snap.tftp?.transfersCompleted ?? 0
        tftpBytesSent = snap.tftp?.totalBytesSent ?? 0

        if let a2 = snap.apple2 {
            apple2Running = a2.isRunning
            apple2BoundAddress = a2.boundAddress ?? ""
            apple2RegisteredNBPTypes = a2.registeredNBPTypes
            apple2BootFiles = a2.bootFiles
            apple2BlocksServed = a2.blocksServed
            apple2BytesServed = a2.bytesServed
            apple2CompletedBoots = a2.completedBoots
            apple2AFPRunning = a2.afpRunning
            apple2AFPConnectedClients = a2.afpConnectedClients
        } else {
            apple2Running = false
            apple2BoundAddress = ""
            apple2RegisteredNBPTypes = []
            apple2AFPRunning = false
            apple2AFPConnectedClients = 0
        }

        var rows: [NetBootActivityRow] = []
        if let bsdp = snap.bsdp {
            for rec in bsdp.recentActivity {
                rows.append(NetBootActivityRow(
                    id: "bsdp-\(rec.id)",
                    protocolLabel: rec.kindLabel,
                    clientLabel: rec.clientMAC,
                    hardwareOrIPLabel: "\(rec.hardwareLabel), \(rec.clientIP)",
                    detailLabel: rec.detail,
                    timestamp: rec.timestamp
                ))
            }
        }
        if let tftp = snap.tftp {
            for rec in tftp.recentTransfers {
                rows.append(NetBootActivityRow(
                    id: "tftp-\(rec.id)",
                    protocolLabel: "TFTP",
                    clientLabel: rec.clientAddress,
                    hardwareOrIPLabel: "blksize \(rec.blockSize)",
                    detailLabel: "\(rec.filename) — \(rec.detail)",
                    timestamp: rec.timestamp
                ))
            }
        }
        if let a2 = snap.apple2 {
            for rec in a2.recentActivity {
                rows.append(NetBootActivityRow(
                    id: "a2boot-\(rec.id)",
                    protocolLabel: "a2boot",
                    clientLabel: rec.clientAddress,
                    hardwareOrIPLabel: rec.stageLabel,
                    detailLabel: rec.detail,
                    timestamp: rec.timestamp
                ))
            }
        }
        rows.sort { $0.timestamp > $1.timestamp }
        if let cutoff = clearedActivityBefore {
            rows.removeAll { $0.timestamp <= cutoff }
        }
        if rows.count > 60 {
            rows.removeLast(rows.count - 60)
        }
        recentActivity = rows

        var parts: [String] = []
        if let bp = boundBSDPPort { parts.append("BSDP :\(bp)") }
        if let tp = boundTFTPPort { parts.append("TFTP :\(tp)") }
        if afpRunning, let ap = boundAFPPort { parts.append("AFP :\(ap)") }
        if apple2Running {
            parts.append(apple2BoundAddress.isEmpty ? "a2boot" : "a2boot \(apple2BoundAddress)")
        }
        statusMessage = parts.isEmpty ? "NetBoot Server is on." : parts.joined(separator: ", ")
    }
}

#endif
