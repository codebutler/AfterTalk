// AFPServerCore.swift
// ClassicShareCLI
//
// Main AFP server orchestrator that coordinates transport, sessions, and volumes.

import Foundation
import AppleTalkCore
import Logging
import AFPProtocol

/// Main AFP server actor
public actor AFPServerCore {
    private let logger = Logger(label: "com.classicshare.afpserver")

    public let serverName: String
    private let transport: ASPServer
    private let nbpService: NBPService
    private var volumes: [AFPServerVolume] = []
    private var sessionHandlers: [UInt8: AFPSessionHandler] = [:]

    // Server configuration
    private let machineType = "ClassicShare"
    private let supportedVersions = ["AFPVersion 2.1", "AFPVersion 2.0"]
    private let supportedUAMs = ["No User Authent"]  // Guest only for now
    private let serverFlags: UInt16 = 0x0001  // SupportsCopyFile

    private var isRunning = false

    public init(
        name: String,
        interface: String,
        localNode: UInt8,
        network: UInt16 = 0xFF00,
        volumes: [AFPServerVolume]
    ) async throws {
        self.serverName = name
        self.volumes = volumes

        // Create ASP server transport
        self.transport = try await ASPServer(
            name: name,
            interface: interface,
            localNode: localNode,
            network: network
        )

        // Create I/O for NBP service (shares the same network)
        let nbpIO = LocalAppleTalkService()
        try await nbpIO.open(interface: interface, promiscuous: true)
        try await nbpIO.setLocalAddress(network: network, node: localNode)

        let localAddress = AppleTalkAddress(network: network, node: localNode, socket: 250)
        self.nbpService = NBPService(io: nbpIO, localAddress: localAddress, serverSocket: 250)

        logger.info("AFPServer '\(name)' initialized on \(network).\(localNode)")
    }

    /// Start the AFP server
    public func start() async throws {
        guard !isRunning else { return }
        isRunning = true

        // Build and set server info
        let serverInfo = buildServerInfo()
        await transport.setServerInfo(serverInfo)

        // Register with NBP for Chooser discovery
        await nbpService.register(object: serverName, type: "AFPServer", zone: "*")
        await nbpService.start()

        // Start transport
        try await transport.startListening()

        logger.info("AFPServer '\(serverName)' started")

        // Process incoming sessions
        for await session in transport.incomingSessions {
            let handler = AFPSessionHandler(
                session: session,
                serverName: serverName,
                volumes: volumes
            )
            sessionHandlers[session.sessionID] = handler

            // Start handling this session
            Task {
                await handler.run()
                await self.removeSession(session.sessionID)
            }
        }
    }

    /// Stop the server
    public func stop() async {
        isRunning = false
        await nbpService.stop()
        await transport.stopListening()

        for (_, handler) in sessionHandlers {
            await handler.close()
        }
        sessionHandlers.removeAll()

        logger.info("AFPServer stopped")
    }

    private func removeSession(_ sessionID: UInt8) {
        sessionHandlers.removeValue(forKey: sessionID)
        logger.debug("Session \(sessionID) removed")
    }

    // MARK: - Server Info Building

    /// Build the server info payload for GetStatus response
    /// Format matches AFPServerInfo parsing in AFPTypes.swift
    private func buildServerInfo() -> Data {
        var data = Data()

        // We'll calculate offsets as we build
        // Header structure:
        // [0-1]: Machine type offset
        // [2-3]: AFP versions offset
        // [4-5]: UAM offset
        // [6-7]: Volume icon offset (0 = none)
        // [8-9]: Server flags
        // [10+]: Server name (Pascal string)

        let headerSize = 10

        // Server name (Pascal string, MacRoman)
        let serverNameBytes = serverName.data(using: .macOSRoman) ?? serverName.data(using: .utf8) ?? Data()
        let serverNamePascal = Data([UInt8(min(serverNameBytes.count, 31))]) + serverNameBytes.prefix(31)

        // Machine type (Pascal string)
        let machineTypeBytes = machineType.data(using: .macOSRoman) ?? Data()
        let machineTypePascal = Data([UInt8(min(machineTypeBytes.count, 31))]) + machineTypeBytes.prefix(31)

        // AFP versions (count + Pascal strings)
        var versionsData = Data([UInt8(supportedVersions.count)])
        for ver in supportedVersions {
            let verBytes = ver.data(using: .macOSRoman) ?? Data()
            versionsData.append(UInt8(min(verBytes.count, 31)))
            versionsData.append(verBytes.prefix(31))
        }

        // UAM list (count + Pascal strings)
        var uamData = Data([UInt8(supportedUAMs.count)])
        for uam in supportedUAMs {
            let uamBytes = uam.data(using: .macOSRoman) ?? Data()
            uamData.append(UInt8(min(uamBytes.count, 31)))
            uamData.append(uamBytes.prefix(31))
        }

        // Calculate offsets
        let machineTypeOffset = UInt16(headerSize + serverNamePascal.count)
        let versionsOffset = machineTypeOffset + UInt16(machineTypePascal.count)
        let uamOffset = versionsOffset + UInt16(versionsData.count)
        let volumeIconOffset: UInt16 = 0  // No icon

        // Build header
        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: versionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)
        data.append(contentsOf: serverFlags.bigEndianBytes)

        // Server name
        data.append(serverNamePascal)

        // Machine type
        data.append(machineTypePascal)

        // Versions
        data.append(versionsData)

        // UAMs
        data.append(uamData)

        return data
    }
}

// MARK: - Byte Order Helpers

extension UInt16 {
    var bigEndianBytes: [UInt8] {
        [UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}

extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

extension Int32 {
    var bigEndianBytes: [UInt8] {
        UInt32(bitPattern: self).bigEndianBytes
    }
}
