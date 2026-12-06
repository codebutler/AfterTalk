// AFPFileSystem.swift
// AfterTalkFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes

import Foundation
import Security
@preconcurrency import FSKit
import Logging
import AFPProtocol
import Shared

// MARK: - Extension Entry Point

@main
struct AfterTalkFSExtension: UnaryFileSystemExtension {
    init() {
        earlyLog("AfterTalkFSExtension: INIT called")
        configureOSLogging()
        earlyLog("AfterTalkFSExtension: logging configured")
    }

    var fileSystem: some FSUnaryFileSystem & FSUnaryFileSystemOperations {
        AFPFileSystem()
    }
}

// MARK: - Keychain Credential Lookup

private enum FSKeychainLookup {
    static let serviceName = "com.codebutler.aftertalk.afp"

    static func lookupPassword(serverKey: String, username: String) -> String? {
        guard !username.isEmpty else { return nil }
        let account = "\(username)@\(serverKey)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - AFP File System

final class AFPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private let logger = Logging.Logger(label: "com.codebutler.aftertalk.fs.filesystem")

    override init() {
        super.init()
        logger.info("AFPFileSystem initialized")
    }

    /// Return a credential-stripped string representation of a URL safe for logging
    private static func sanitizedURLDescription(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<redacted-url>"
        }
        comps.user = nil
        comps.password = nil
        return comps.string ?? "<redacted-url>"
    }

    // MARK: - FSUnaryFileSystemOperations

    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, Error?) -> Void) {
        guard let urlResource = resource as? FSGenericURLResource else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let url = urlResource.url
        logger.info("probeResource: URL = \(Self.sanitizedURLDescription(url))")

        guard url.scheme == "aft" || url.scheme == "aft+at" || url.scheme == "aft+udp" else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let containerID = FSContainerIdentifier(uuid: UUID())
        let name: String
        if url.scheme == "aft+at" {
            let interface = url.host ?? "unknown"
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            let addressPart = pathComponents.first ?? ""
            name = "\(interface)/\(addressPart)"
        } else if url.scheme == "aft+udp" {
            let bindAddr = url.host ?? "0.0.0.0"
            let bindPort = url.port ?? 1029
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            let addressPart = pathComponents.first ?? ""
            name = "\(bindAddr):\(bindPort)/\(addressPart)"
        } else {
            name = url.host ?? "AFP Volume"
        }

        reply(FSProbeResult.usable(name: name, containerID: containerID), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (FSVolume?, Error?) -> Void) {
        let urlResource = resource as? FSGenericURLResource
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSVolume?, Error?) -> Void).self)

        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, AFPFSError.invalidResource)
                return
            }
            do {
                let volume = try await self.loadResourceAsync(urlResource: urlResource, options: options)
                self.containerStatus = .ready
                sendableReply(volume, nil)
            } catch {
                self.logger.error("Failed to load resource: \(error.localizedDescription)")
                sendableReply(nil, error)
            }
        }
    }

    private func loadResourceAsync(urlResource: FSGenericURLResource?, options: FSTaskOptions) async throws -> FSVolume {
        guard let urlResource = urlResource else {
            throw AFPFSError.invalidResource
        }

        let url = urlResource.url
        guard url.scheme == "aft" || url.scheme == "aft+at" || url.scheme == "aft+udp" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading AFT resource: \(Self.sanitizedURLDescription(url))")

        // Use URLComponents so percent-encoded usernames/passwords are properly decoded
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let username = components?.user ?? url.user?.removingPercentEncoding ?? ""
        var password = components?.password ?? url.password?.removingPercentEncoding ?? ""
        let isGuest = username.isEmpty || username.lowercased() == "guest"

        let transport: XPCTransport
        let connectionInfo: AFPConnectionInfo
        let volumeName: String
        let keychainServerKey: String

        if url.scheme == "aft+at" {
            guard let interface = url.host, !interface.isEmpty else {
                throw AFPFSError.invalidURL("Missing interface name")
            }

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
                throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString)")
            }

            volumeName = pathComponents.dropFirst().joined(separator: "/")
            keychainServerKey = "\(serverNet).\(serverNode).\(serverSocket)"
            if !isGuest && password.isEmpty {
                password = FSKeychainLookup.lookupPassword(serverKey: keychainServerKey, username: username) ?? ""
            }

            logger.info("Connecting via AppleTalk: interface=\(interface) server=\(keychainServerKey) volume='\(volumeName)' user=\(isGuest ? "guest" : username)")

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
        } else if url.scheme == "aft+udp" {
            let bindAddress = url.host ?? "0.0.0.0"
            let rawPort = url.port ?? 1029
            guard let bindPort = UInt16(exactly: rawPort), bindPort > 0 else {
                throw AFPFSError.invalidURL("Invalid UDP port: \(rawPort)")
            }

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
                throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString)")
            }

            volumeName = pathComponents.dropFirst().joined(separator: "/")
            keychainServerKey = "\(serverNet).\(serverNode).\(serverSocket)"
            if !isGuest && password.isEmpty {
                password = FSKeychainLookup.lookupPassword(serverKey: keychainServerKey, username: username) ?? ""
            }

            logger.info("Connecting via UDP tunnel: bind=\(bindAddress):\(bindPort) server=\(keychainServerKey) volume='\(volumeName)'")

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
            guard let host = url.host, !host.isEmpty else {
                throw AFPFSError.invalidURL("Missing host")
            }

            let rawPort = url.port ?? 548
            guard let port = UInt16(exactly: rawPort), port > 0 else {
                throw AFPFSError.invalidURL("Invalid TCP port: \(rawPort)")
            }
            volumeName = url.pathComponents.dropFirst().joined(separator: "/")
            keychainServerKey = "\(host):\(port)"
            if !isGuest && password.isEmpty {
                password = FSKeychainLookup.lookupPassword(serverKey: keychainServerKey, username: username) ?? ""
            }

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
            OSLogHandler.xpcConnection = transport.xpcConnection
        } catch {
            logger.error("XPC connection failed: \(error.localizedDescription)")
            throw AFPFSError.invalidURL("XPC connection failed - is AfterTalk helper running? Error: \(error.localizedDescription)")
        }

        if isGuest {
            try await client.loginGuest()
            await transport.setConnectionInfo(username: "guest")
        } else {
            try await client.login(username: username, password: password)
            await transport.setConnectionInfo(username: username)
        }

        let availableVolumes = try await client.getVolumes()

        var targetVolume = volumeName
        if targetVolume.isEmpty && !availableVolumes.isEmpty {
            targetVolume = availableVolumes[0].name
        }

        guard availableVolumes.contains(where: { $0.name == targetVolume }) else {
            throw AFPFSError.volumeNotFound(targetVolume)
        }

        let afpVolumeID = try await client.openVolume(name: targetVolume, password: nil)

        let volumeID = FSVolume.Identifier(uuid: UUID())
        let volumeFSName = FSFileName(string: targetVolume)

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

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (Error?) -> Void) {
        logger.info("Unloading AFP resource")
        containerStatus = .notReady(status: POSIXError(.EAGAIN))
        reply(nil)
    }

    func didFinishLoading() {
        logger.info("AFP file system extension loaded and ready")
    }
}

// MARK: - Errors

enum AFPFSError: LocalizedError {
    case invalidResource
    case invalidURL(String)
    case volumeNotFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidResource:
            return "Invalid FSKit resource"
        case .invalidURL(let reason):
            return "Invalid AFP URL: \(reason)"
        case .volumeNotFound(let name):
            return "AFP volume not found: \(name)"
        }
    }
}
