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

private enum FSKeychainLookup {
    static func lookupPassword(serverKey: String, username: String) -> String? {
        AFPKeychainStore.loadPassword(serverKey: serverKey, username: username)
    }

    static func lookupVolumePassword(serverKey: String, volumeName: String) -> String? {
        AFPKeychainStore.loadVolumePassword(serverKey: serverKey, volumeName: volumeName)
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

        // Use URLComponents so percent-encoded usernames/passwords are properly decoded
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let username = components?.user ?? url.user?.removingPercentEncoding ?? ""
        var password = components?.password ?? url.password?.removingPercentEncoding ?? ""
        let isGuest = username.isEmpty || username.lowercased() == "guest"

        // Detect read-only mount request from either mount(8) task options (-o rdonly / -r)
        // or URL query (?readonly=1 / ?ro=1).
        let taskRequestsReadOnly = options.taskOptions.contains { opt in
            let lower = opt.lowercased()
            if lower == "rdonly" || lower == "ro" || lower == "-r" || lower == "readonly" {
                return true
            }
            return lower.split(separator: ",").contains { $0 == "rdonly" || $0 == "ro" || $0 == "readonly" }
        }
        let queryRequestsReadOnly = (components?.queryItems ?? []).contains { item in
            let name = item.name.lowercased()
            guard name == "readonly" || name == "ro" || name == "rdonly" else { return false }
            guard let val = item.value?.lowercased(), !val.isEmpty else { return true }
            return val == "1" || val == "true" || val == "yes"
        }
        let isReadOnly = taskRequestsReadOnly || queryRequestsReadOnly

        let transport: any AFPTransport
        let connectionInfo: AFPConnectionInfo
        let volumeName: String
        let keychainServerKey: String

        if url.scheme == "aft+at" {
            // AppleTalk URL: aft+at://user:pass@interface/net.node.socket/volumeName
            guard let interface = url.host, !interface.isEmpty else {
                throw AFPFSError.invalidURL("Missing interface name")
            }

            let pathComponents = url.pathComponents.filter { $0 != "/" }
            guard !pathComponents.isEmpty else {
                throw AFPFSError.invalidURL("Missing AppleTalk address")
            }

            let addressString = pathComponents[0]
            guard let serverAddress = try? AddressParser.parseAddress(addressString) else {
                throw AFPFSError.invalidURL("Invalid AppleTalk address: \(addressString)")
            }

            volumeName = pathComponents.dropFirst().joined(separator: "/")
            keychainServerKey = serverAddress.description
            if !isGuest && password.isEmpty {
                password = FSKeychainLookup.lookupPassword(serverKey: keychainServerKey, username: username) ?? ""
            }

            logger.info("Connecting via AppleTalk: interface=\(interface) server=\(keychainServerKey) volume='\(volumeName)' user=\(isGuest ? "guest" : username)")

            transport = AppleTalkTransport(
                interface: interface,
                serverSLS: serverAddress,
                localNode: 1,
                ioFactory: { XPCDDPDatagramIO() }
            )
            connectionInfo = AFPConnectionInfo(
                interface: interface,
                serverNet: serverAddress.network,
                serverNode: serverAddress.node,
                serverSocket: serverAddress.socket,
                username: username,
                password: password,
                volumeName: volumeName,
                isGuest: isGuest
            )
        } else {
            guard let host = AFPMountRequest.tcpHost(of: url) else {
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

            let frameTransport = XPCDSIFrameTransport(host: host, port: port)
            transport = DSITransport(frameTransport: frameTransport)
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
        if isReadOnly {
            await client.setReadOnly(true)
        }

        do {
            try await client.connect()
        } catch {
            logger.error("Connection failed: \(error.localizedDescription)")
            throw AFPFSError.invalidURL("Connection failed - is AfterTalk helper running? Error: \(error.localizedDescription)")
        }

        var targetVolume: String
        let volumePassword: String?
        let afpVolumeID: UInt16
        let volumeParams: AFPVolumeInfo?
        do {
            if isGuest {
                try await client.loginGuest()
            } else {
                try await client.login(
                    username: username, password: password,
                    allowCleartext: AFPTemporaryMountLogin.allowsCleartextPassword(
                        for: url, serverKey: keychainServerKey, username: username
                    )
                )
            }

            let availableVolumes = try await client.getVolumes()

            targetVolume = volumeName
            if targetVolume.isEmpty && !availableVolumes.isEmpty {
                targetVolume = availableVolumes[0].name
            }

            guard let matchedVolume = availableVolumes.first(where: { $0.name == targetVolume }) else {
                throw AFPFSError.volumeNotFound(targetVolume)
            }

            volumePassword = matchedVolume.hasPassword
                ? FSKeychainLookup.lookupVolumePassword(serverKey: keychainServerKey, volumeName: targetVolume)
                : nil

            afpVolumeID = try await client.openVolume(name: targetVolume, password: volumePassword)
            volumeParams = try? await client.getVolumeParams(afpVolumeID)
        } catch {
            // Otherwise the session lives on in the extension, and a classic Mac allows only a few.
            await client.disconnect()
            throw error
        }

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
                volumePassword: volumePassword,
                isGuest: isGuest,
                isReadOnly: isReadOnly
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
                volumePassword: volumePassword,
                isGuest: isGuest,
                isReadOnly: isReadOnly
            )
        }

        let volume = AFPVolume(
            volumeID: volumeID,
            volumeName: volumeFSName,
            client: client,
            afpVolumeID: afpVolumeID,
            connectionInfo: finalConnectionInfo,
            initialTotalBytes: volumeParams.flatMap { $0.totalBytes > 0 ? $0.totalBytes : nil },
            initialFreeBytes: volumeParams.flatMap { $0.totalBytes > 0 ? $0.freeBytes : nil }
        )

        logger.info("Successfully loaded volume '\(targetVolume)' (readOnly=\(isReadOnly), hasVolPassword=\(volumePassword != nil))")
        return volume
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
