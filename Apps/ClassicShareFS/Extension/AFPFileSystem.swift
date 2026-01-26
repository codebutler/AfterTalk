// AFPFileSystem.swift
// ClassicShareFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes
// Allows mounting Classic Mac OS (System 7/8/9) file shares in modern Finder

import Foundation
@preconcurrency import FSKit
import Logging
import AFPProtocol
import Shared

// MARK: - Extension Entry Point

/// Main entry point for the FSKit extension
@main
struct ClassicShareFSExtension: UnaryFileSystemExtension {
    init() {
        earlyLog("ClassicShareFSExtension: INIT called")
        // Configure swift-log to output to OSLog BEFORE any Logger is created
        configureOSLogging(level: .trace)
        earlyLog("ClassicShareFSExtension: logging configured")
    }

    var fileSystem: some FSUnaryFileSystem & FSUnaryFileSystemOperations {
        earlyLog("ClassicShareFSExtension: fileSystem property accessed")
        return AFPFileSystem()
    }
}

// MARK: - AFP File System

/// FSKit file system implementation for AFP volumes
final class AFPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private let logger = Logging.Logger(label: "com.classicshare.fs.filesystem")

    override init() {
        super.init()
        logger.info("AFPFileSystem initialized")
    }

    // MARK: - FSUnaryFileSystemOperations

    /// Probe a resource to check if we can handle it
    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, Error?) -> Void) {
        logger.info("probeResource called with resource: \(String(describing: resource))")

        guard let urlResource = resource as? FSGenericURLResource else {
            logger.info("probeResource: not a FSGenericURLResource")
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let url = urlResource.url
        logger.info("probeResource: URL = \(url.absoluteString)")

        // Support TCP (csafp://), EtherTalk (csafp+at://), and UDP tunnel (csafp+udp://)
        guard url.scheme == "csafp" || url.scheme == "csafp+at" || url.scheme == "csafp+udp" else {
            logger.info("probeResource: wrong scheme \(url.scheme ?? "nil")")
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        // We recognize AFP URLs
        let containerID = FSContainerIdentifier(uuid: UUID())
        let name: String
        if url.scheme == "csafp+at" {
            // AppleTalk: host is interface name, path contains address
            let interface = url.host ?? "unknown"
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            let addressPart = pathComponents.first ?? ""
            name = "\(interface)/\(addressPart)"
        } else if url.scheme == "csafp+udp" {
            // UDP tunnel: host:port is bind address, path contains address
            let bindAddr = url.host ?? "0.0.0.0"
            let bindPort = url.port ?? 1029
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            let addressPart = pathComponents.first ?? ""
            name = "\(bindAddr):\(bindPort)/\(addressPart)"
        } else {
            name = url.host ?? "AFP Volume"
        }
        logger.info("probeResource: recognized, name = \(name)")
        reply(FSProbeResult.usable(name: name, containerID: containerID), nil)
    }

    /// Load a resource and present it as a volume
    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (FSVolume?, Error?) -> Void) {
        // Capture what we need before entering async context
        let urlResource = resource as? FSGenericURLResource

        // Use assumeIsolated to suppress Sendable check for callback
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSVolume?, Error?) -> Void).self)

        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, AFPFSError.invalidResource)
                return
            }
            do {
                let volume = try await self.loadResourceAsync(urlResource: urlResource, options: options)
                // Set container status to ready
                self.containerStatus = .ready
                sendableReply(volume, nil)
            } catch {
                self.logger.error("Failed to load resource: \(error.localizedDescription)")
                sendableReply(nil, error)
            }
        }
    }

    private func loadResourceAsync(urlResource: FSGenericURLResource?, options: FSTaskOptions) async throws -> FSVolume {
        // Extract URL from resource
        guard let urlResource = urlResource else {
            throw AFPFSError.invalidResource
        }

        let url = urlResource.url
        guard url.scheme == "csafp" || url.scheme == "csafp+at" || url.scheme == "csafp+udp" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading CSAFP resource: \(url.absoluteString)")

        let username = url.user ?? ""
        let password = url.password ?? ""
        let isGuest = username.isEmpty || username.lowercased() == "guest"

        let transport: XPCTransport
        let connectionInfo: AFPConnectionInfo
        let volumeName: String

        if url.scheme == "csafp+at" {
            // AppleTalk URL: csafp+at://user:pass@interface/net.node.socket/volumeName
            // host = interface name (e.g., vmenet0)
            // path = /net.node.socket/volumeName or just /net.node.socket
            guard let interface = url.host, !interface.isEmpty else {
                throw AFPFSError.invalidURL("Missing interface name")
            }

            // Parse path components - first is address (net.node.socket), rest is volume name
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            guard !pathComponents.isEmpty else {
                throw AFPFSError.invalidURL("Missing AppleTalk address")
            }

            let addressString = pathComponents[0]
            let addressParts = addressString.split(separator: ".")
            guard addressParts.count == 3,
                  let serverNet = UInt16(addressParts[0]),
                  let serverNode = UInt8(addressParts[1]),
                  let serverSocket = UInt8(addressParts[2]) else {
                throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString). Expected format: net.node.socket (e.g., 65280.226.254)")
            }

            // Volume name is everything after the address
            volumeName = pathComponents.dropFirst().joined(separator: "/")

            logger.info("Connecting via AppleTalk: interface=\(interface) server=\(serverNet).\(serverNode).\(serverSocket) volume='\(volumeName)' user=\(isGuest ? "guest" : username)")

            let xpcNetworkTransport = XPCNetworkTransport(.etherTalk(interface: interface))
            transport = XPCTransport(
                xpcTransport: xpcNetworkTransport,
                serverNet: serverNet,
                serverNode: serverNode,
                serverSocket: serverSocket,
                clientHandler: XPCClientHandler(),
                onInvalidation: { OSLogHandler.xpcConnection = nil }
            )
            connectionInfo = AFPConnectionInfo(
                interface: interface,
                serverNet: serverNet,
                serverNode: serverNode,
                serverSocket: serverSocket,
                username: username,
                password: password,
                volumeName: volumeName,
                isGuest: isGuest
            )
        } else if url.scheme == "csafp+udp" {
            // UDP tunnel URL: csafp+udp://user:pass@bindAddr:port/net.node.socket/volumeName
            // host = bind address (e.g., 0.0.0.0)
            // port = UDP port (e.g., 1029)
            // path = /net.node.socket/volumeName
            let bindAddress = url.host ?? "0.0.0.0"
            let bindPort = UInt16(url.port ?? 1029)

            // Parse path components - first is address (net.node.socket), rest is volume name
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            guard !pathComponents.isEmpty else {
                throw AFPFSError.invalidURL("Missing AppleTalk address")
            }

            let addressString = pathComponents[0]
            let addressParts = addressString.split(separator: ".")
            guard addressParts.count == 3,
                  let serverNet = UInt16(addressParts[0]),
                  let serverNode = UInt8(addressParts[1]),
                  let serverSocket = UInt8(addressParts[2]) else {
                throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString). Expected format: net.node.socket (e.g., 0.226.251)")
            }

            // Volume name is everything after the address
            volumeName = pathComponents.dropFirst().joined(separator: "/")

            logger.info("Connecting via UDP tunnel: bind=\(bindAddress):\(bindPort) server=\(serverNet).\(serverNode).\(serverSocket) volume='\(volumeName)' user=\(isGuest ? "guest" : username)")

            let xpcNetworkTransport = XPCNetworkTransport(.udp(bindAddress: bindAddress, port: bindPort))
            transport = XPCTransport(
                xpcTransport: xpcNetworkTransport,
                serverNet: serverNet,
                serverNode: serverNode,
                serverSocket: serverSocket,
                clientHandler: XPCClientHandler(),
                onInvalidation: { OSLogHandler.xpcConnection = nil }
            )
            connectionInfo = AFPConnectionInfo(
                interface: "\(bindAddress):\(bindPort)",
                serverNet: serverNet,
                serverNode: serverNode,
                serverSocket: serverSocket,
                username: username,
                password: password,
                volumeName: volumeName,
                isGuest: isGuest
            )
        } else {
            // TCP URL: csafp://user:pass@host:port/volumeName
            guard let host = url.host, !host.isEmpty else {
                throw AFPFSError.invalidURL("Missing host")
            }

            let port = UInt16(url.port ?? 548)
            volumeName = url.pathComponents.dropFirst().joined(separator: "/")

            logger.info("Connecting via TCP: \(host):\(port) volume='\(volumeName)' user=\(isGuest ? "guest" : username)")

            let xpcNetworkTransport = XPCNetworkTransport(.tcp(host: host, port: port))
            transport = XPCTransport(
                xpcTransport: xpcNetworkTransport,
                serverNet: 0,
                serverNode: 0,
                serverSocket: 0,
                clientHandler: XPCClientHandler(),
                onInvalidation: { OSLogHandler.xpcConnection = nil }
            )
            connectionInfo = AFPConnectionInfo(
                host: host,
                port: port,
                username: username,
                password: password,
                volumeName: volumeName,
                isGuest: isGuest
            )
        }

        let client = AFPClient(transport: transport)

        do {
            try await client.connect()
            // Enable log forwarding to main app
            OSLogHandler.xpcConnection = await transport.xpcConnection
        } catch {
            logger.error("XPC connection failed: \(error.localizedDescription)")
            throw AFPFSError.invalidURL("XPC connection failed - is ClassicShare helper running? Error: \(error.localizedDescription)")
        }

        // Authenticate
        if isGuest {
            try await client.loginGuest()
            await transport.setConnectionInfo(username: "guest")
        } else {
            try await client.login(username: username, password: password)
            await transport.setConnectionInfo(username: username)
        }

        // Get available volumes
        let availableVolumes = try await client.getVolumes()
        logger.debug("Available volumes: \(availableVolumes.map { $0.name })")

        // Find and open the requested volume
        var targetVolume = volumeName
        if targetVolume.isEmpty && !availableVolumes.isEmpty {
            targetVolume = availableVolumes[0].name
            logger.info("No volume specified, using '\(targetVolume)'")
        }

        guard availableVolumes.contains(where: { $0.name == targetVolume }) else {
            throw AFPFSError.volumeNotFound(targetVolume)
        }

        // Open the volume
        let afpVolumeID = try await client.openVolume(name: targetVolume, password: nil)

        // Create and return the FSVolume
        let volumeID = FSVolume.Identifier(uuid: UUID())
        let volumeFSName = FSFileName(string: targetVolume)

        // Update connection info with resolved volume name
        let finalConnectionInfo: AFPConnectionInfo
        switch connectionInfo.transport {
        case .tcp(let host, let port):
            finalConnectionInfo = AFPConnectionInfo(
                host: host,
                port: port,
                username: username,
                password: password,
                volumeName: targetVolume,
                isGuest: isGuest
            )
        case .appleTalk(let interface, let serverNet, let serverNode, let serverSocket):
            finalConnectionInfo = AFPConnectionInfo(
                interface: interface,
                serverNet: serverNet,
                serverNode: serverNode,
                serverSocket: serverSocket,
                username: username,
                password: password,
                volumeName: targetVolume,
                isGuest: isGuest
            )
        }

        let volume = AFPVolume(
            volumeID: volumeID,
            volumeName: volumeFSName,
            client: client,
            afpVolumeID: afpVolumeID,
            connectionInfo: finalConnectionInfo
        )

        logger.info("Successfully loaded volume '\(targetVolume)'")
        return volume
    }

    /// Unload a resource
    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (Error?) -> Void) {
        logger.info("Unloading AFP resource")
        // Set to not ready - use EAGAIN to indicate resource unavailable
        containerStatus = .notReady(status: POSIXError(.EAGAIN))
        reply(nil)
    }

    /// Called when the extension has finished loading
    func didFinishLoading() {
        logger.info("AFP file system extension loaded and ready")
    }
}

// MARK: - Errors

enum AFPFSError: Error, LocalizedError {
    case invalidResource
    case invalidURL(String)
    case volumeNotFound(String)
    case notMounted

    var errorDescription: String? {
        switch self {
        case .invalidResource:
            return "Invalid AFP resource"
        case .invalidURL(let reason):
            return "Invalid AFP URL: \(reason)"
        case .volumeNotFound(let name):
            return "Volume '\(name)' not found on server"
        case .notMounted:
            return "Volume is not mounted"
        }
    }
}
