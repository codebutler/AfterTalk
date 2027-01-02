// AFPFileSystem.swift
// AfterTalkFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes

import Foundation
import Security
@preconcurrency import FSKit
import Logging
import AFPProtocol
import AppleTalkCore
import CrashReporting
import Shared

// MARK: - Extension Entry Point

/// Entry point of the Finder extension.
@main
struct AfterTalkFSExtension: UnaryFileSystemExtension {
    init() {
        earlyLog("AfterTalkFSExtension: INIT called")
        configureOSLogging()
        CrashReportingService.shared.startIfAllowed(
            config: .forComponent(.fskitExtension)
        )
        earlyLog("AfterTalkFSExtension: logging configured")
    }

    var fileSystem: some FSUnaryFileSystem & FSUnaryFileSystemOperations {
        AFPFileSystem()
    }
}

// MARK: - Keychain Credential Lookup

/// Reads the passwords that the app saved for a mount.
private enum FSKeychainLookup {
    static func lookupPassword(serverKey: String, username: String) -> String? {
        AFPKeychainStore.loadPassword(serverKey: serverKey, username: username)
    }

    static func lookupVolumePassword(serverKey: String, volumeName: String) -> String? {
        AFPKeychainStore.loadVolumePassword(serverKey: serverKey, volumeName: volumeName)
    }
}

// MARK: - AFP File System

/// Mounts AFP volumes for the Finder: FSKit asks it to turn a mount URL into an ``AFPVolume``.
///
/// Unchecked because `FSUnaryFileSystem` is not `Sendable`. This class has no variables.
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

    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        guard let urlResource = resource as? FSGenericURLResource else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let url = urlResource.url
        logger.info("probeResource: URL = \(Self.sanitizedURLDescription(url))")

        guard url.scheme == "aft" || url.scheme == "aft+at" else {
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
        } else {
            name = AFPMountRequest.tcpHost(of: url) ?? "AFP Volume"
        }

        reply(FSProbeResult.usable(name: name, containerID: containerID), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (FSVolume?, (any Error)?) -> Void) {
        let urlResource = resource as? FSGenericURLResource
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSVolume?, (any Error)?) -> Void).self)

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
        guard url.scheme == "aft" || url.scheme == "aft+at" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading AFT resource: \(Self.sanitizedURLDescription(url))")

        let (transport, volumeName, serverKey) = try Self.parseServer(url)
        // Use URLComponents so percent-encoded usernames/passwords are properly decoded
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let username = components?.user ?? url.user?.removingPercentEncoding ?? ""
        var connectionInfo = AFPConnectionInfo(
            transport: transport,
            username: username,
            password: components?.password ?? url.password?.removingPercentEncoding ?? "",
            volumeName: volumeName,
            isGuest: username.isEmpty || username.lowercased() == "guest",
            isReadOnly: Self.isReadOnlyMount(options: options, queryItems: components?.queryItems ?? [])
        )
        if !connectionInfo.isGuest && connectionInfo.password.isEmpty {
            connectionInfo.password = FSKeychainLookup.lookupPassword(serverKey: serverKey, username: username) ?? ""
        }

        logger.info("Connecting to \(serverKey) volume='\(volumeName)' user=\(connectionInfo.isGuest ? "guest" : username)")
        let client = AFPClient(transport: Self.makeTransport(transport))
        if connectionInfo.isReadOnly {
            await client.setReadOnly(true)
        }
        do {
            try await client.connect()
        } catch {
            logger.error("Connection failed: \(error.localizedDescription)")
            throw AFPFSError.invalidURL("Connection failed - is AfterTalk helper running? Error: \(error.localizedDescription)")
        }

        let afpVolumeID: UInt16
        do {
            try await Self.logIn(
                client, connectionInfo,
                allowCleartext: AFPTemporaryMountLogin.allowsCleartextPassword(
                    for: url, serverKey: serverKey, username: username
                )
            )
            afpVolumeID = try await Self.openVolume(client, &connectionInfo, serverKey: serverKey)
        } catch {
            // Otherwise the session lives on in the extension, and a classic Mac allows only a few.
            await client.disconnect()
            throw error
        }

        let volumeParams = try? await client.getVolumeParams(afpVolumeID)
        let volume = AFPVolume(
            volumeID: FSVolume.Identifier(uuid: UUID()),
            volumeName: FSFileName(string: connectionInfo.volumeName),
            client: client,
            afpVolumeID: afpVolumeID,
            connectionInfo: connectionInfo,
            initialTotalBytes: volumeParams.flatMap { $0.totalBytes > 0 ? $0.totalBytes : nil },
            initialFreeBytes: volumeParams.flatMap { $0.totalBytes > 0 ? $0.freeBytes : nil }
        )

        logger.info("Successfully loaded volume '\(connectionInfo.volumeName)' (readOnly=\(connectionInfo.isReadOnly), hasVolPassword=\(connectionInfo.volumePassword != nil))")
        return volume
    }

    /// The server and volume that a mount URL names, and the name that the server's passwords have in the Keychain.
    private static func parseServer(
        _ url: URL
    ) throws -> (transport: AFPConnectionInfo.Transport, volumeName: String, serverKey: String) {
        guard url.scheme == "aft+at" else {
            guard let host = AFPMountRequest.tcpHost(of: url) else {
                throw AFPFSError.invalidURL("Missing host")
            }
            let rawPort = url.port ?? 548
            guard let port = UInt16(exactly: rawPort), port > 0 else {
                throw AFPFSError.invalidURL("Invalid TCP port: \(rawPort)")
            }
            let volumeName = url.pathComponents.dropFirst().joined(separator: "/")
            return (.tcp(host: host, port: port), volumeName, "\(host):\(port)")
        }

        // AppleTalk URL: aft+at://user:pass@interface/net.node.socket/volumeName
        guard let interface = url.host, !interface.isEmpty else {
            throw AFPFSError.invalidURL("Missing interface name")
        }
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard let addressString = pathComponents.first else {
            throw AFPFSError.invalidURL("Missing AppleTalk address")
        }
        guard let address = try? AddressParser.parseAddress(addressString) else {
            throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString)")
        }
        let transport = AFPConnectionInfo.Transport.appleTalk(
            interface: interface,
            serverNet: address.network,
            serverNode: address.node,
            serverSocket: address.socket
        )
        return (transport, pathComponents.dropFirst().joined(separator: "/"), address.description)
    }

    private static func makeTransport(_ transport: AFPConnectionInfo.Transport) -> any AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            return DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
        case .appleTalk(let interface, let network, let node, let socket):
            return AppleTalkTransport(
                interface: interface,
                serverSLS: AppleTalkAddress(network: network, node: node, socket: socket),
                localNode: 1,
                ioFactory: { XPCDDPDatagramIO() }
            )
        }
    }

    /// Whether the mount should be read-only, from either mount(8) task options (-o rdonly / -r)
    /// or the URL's query (?readonly=1 / ?ro=1).
    private static func isReadOnlyMount(options: FSTaskOptions, queryItems: [URLQueryItem]) -> Bool {
        let isInOptions = options.taskOptions.contains { option in
            let option = option.lowercased()
            return option == "-r"
                || option.split(separator: ",").contains { $0 == "rdonly" || $0 == "ro" || $0 == "readonly" }
        }
        return isInOptions || queryItems.contains { item in
            guard ["readonly", "ro", "rdonly"].contains(item.name.lowercased()) else { return false }
            guard let value = item.value?.lowercased(), !value.isEmpty else { return true }
            return value == "1" || value == "true" || value == "yes"
        }
    }

    private static func logIn(
        _ client: AFPClient, _ info: AFPConnectionInfo, allowCleartext: Bool
    ) async throws {
        if info.isGuest {
            try await client.loginGuest()
        } else {
            try await client.login(
                username: info.username, password: info.password, allowCleartext: allowCleartext
            )
        }
    }

    /// Opens the volume that `info` names, or the first one, and notes its name and password in `info`.
    private static func openVolume(
        _ client: AFPClient, _ info: inout AFPConnectionInfo, serverKey: String
    ) async throws -> UInt16 {
        let volumes = try await client.getVolumes()
        if info.volumeName.isEmpty, let first = volumes.first {
            info.volumeName = first.name
        }
        guard let volume = volumes.first(where: { $0.name == info.volumeName }) else {
            throw AFPFSError.volumeNotFound(info.volumeName)
        }
        if volume.hasPassword {
            info.volumePassword = FSKeychainLookup.lookupVolumePassword(
                serverKey: serverKey, volumeName: info.volumeName
            )
        }
        return try await client.openVolume(name: info.volumeName, password: info.volumePassword)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        logger.info("Unloading AFP resource")
        containerStatus = .notReady(status: POSIXError(.EAGAIN))
        reply(nil)
    }

    func didFinishLoading() {
        logger.info("AFP file system extension loaded and ready")
    }
}

// MARK: - Errors

/// Why a volume could not be mounted.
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
