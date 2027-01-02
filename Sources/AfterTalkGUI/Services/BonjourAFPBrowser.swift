// BonjourAFPBrowser.swift
// AfterTalkGUI
//
// Live Bonjour (`_afpovertcp._tcp`) AFP server discovery using Network.framework.
// Runs independently of AppleTalk Active/Inactive state and asynchronously probes
// each discovered endpoint with DSI GetStatus (FPGetSrvrInfo, no login) to fetch
// server name, ServerSignature, AFP versions, and UAM compatibility.

#if os(macOS)
import Darwin
import Network
import os
#endif
import Foundation
import Logging
import AFPProtocol
import AfterTalkClient
import SwiftImGui

/// An AFP-over-TCP server discovered via Bonjour (`_afpovertcp._tcp`).
struct BonjourAFPServer: Identifiable, Equatable, Sendable {
    let id: String
    let serviceName: String
    let domain: String
    var resolvedHost: String?
    var port: UInt16
    var serverName: String?
    var machineType: String?
    /// Passive hardware model identifier from Bonjour `_device-info._tcp` TXT `model=...`
    /// (e.g. `"PowerMac3,6"`, `"PowerMac10,1"`, `"PowerBook6,5"`, `"iMac"`, `"Xserve"`).
    var deviceModel: String?
    var supportedUAMs: [String]
    var supportedAFPVersions: [String]
    var serverSignature: Data?
    var hasCompatibleUAM: Bool
    var incompatibilityReason: String?

    /// Display name for the Chooser: prefers the AFP server name from FPGetSrvrInfo
    /// when probed and non-empty, falling back to the Bonjour instance name.
    var displayName: String {
        if let probed = serverName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probed.isEmpty, probed != "Unknown" {
            return probed
        }
        return serviceName
    }

    /// Detailed tooltip text when the server's UAMs are incompatible with AfterTalk.
    var incompatibilityTooltip: String {
        if !supportedUAMs.isEmpty {
            let list = supportedUAMs.joined(separator: ", ")
            return "Unsupported authentication method (server advertises: \(list))."
        }
        if let reason = incompatibilityReason, !reason.isEmpty {
            return "Cannot connect: \(reason)."
        }
        return "Server requires an unsupported authentication method."
    }

    init(
        id: String? = nil,
        serviceName: String,
        domain: String = "local.",
        resolvedHost: String? = nil,
        port: UInt16 = 548,
        serverName: String? = nil,
        machineType: String? = nil,
        deviceModel: String? = nil,
        supportedUAMs: [String] = [],
        supportedAFPVersions: [String] = [],
        serverSignature: Data? = nil,
        hasCompatibleUAM: Bool = true,
        incompatibilityReason: String? = nil
    ) {
        self.id = id ?? "\(serviceName)|\(domain)"
        self.serviceName = serviceName
        self.domain = domain
        self.resolvedHost = resolvedHost
        self.port = port
        self.serverName = serverName
        self.machineType = machineType
        self.deviceModel = deviceModel
        self.supportedUAMs = supportedUAMs
        self.supportedAFPVersions = supportedAFPVersions
        self.serverSignature = serverSignature
        self.hasCompatibleUAM = hasCompatibleUAM
        self.incompatibilityReason = incompatibilityReason
    }

    /// Evaluate whether the server's advertised UAM list includes any method
    /// supported by AfterTalk over DSI/TCP (or Guest / No User Authent).
    static func evaluateUAMCompatibility(supportedUAMs: [String]) -> (compatible: Bool, reason: String?) {
        PlatformBridge.evaluateTCPServerUAMCompatibility(supportedUAMs: supportedUAMs)
    }
}

#if os(macOS)
/// Why a server found with Bonjour did not tell about itself.
private enum BonjourProbeError: Error, Sendable {
    case timeout
    case noEndpoint
    case connectionClosed
    case invalidReply
}

/// Thread-safe one-shot wrapper around a `CheckedContinuation` so callbacks from
/// `NWConnection` and timeout tasks can never double-resume.
private final class OnceContinuation<T: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<CheckedContinuation<T, any Error>?>

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.lock = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resume(returning value: T) {
        let cont = lock.withLock { state -> CheckedContinuation<T, any Error>? in
            defer { state = nil }
            return state
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        let cont = lock.withLock { state -> CheckedContinuation<T, any Error>? in
            defer { state = nil }
            return state
        }
        cont?.resume(throwing: error)
    }
}

/// What a server found with Bonjour has told about itself.
private struct BonjourProbeOutcome: Sendable {
    var resolvedHost: String?
    var port: UInt16
    var serverName: String?
    var machineType: String?
    var supportedUAMs: [String]
    var supportedAFPVersions: [String]
    var serverSignature: Data?
    var didParseServerInfo: Bool
}

/// Finds AFP servers with Bonjour.
@MainActor
final class BonjourAFPBrowser {
    private let logger = Logger(label: "com.codebutler.aftertalk.gui.bonjour")
    private static let serviceType = "_afpovertcp._tcp"
    private static let deviceInfoServiceType = VintageHardwareIconCatalog.bonjourDeviceInfoServiceType
    private static let probeTimeout: Duration = .seconds(3)
    private static let ipv4PreferenceTimeout: Duration = .milliseconds(900)

    @State var isBrowsing: Bool = false
    @State var servers: [BonjourAFPServer] = []

    /// Callback fired whenever the discovered Bonjour server list or browsing state changes.
    var onUpdate: (() -> Void)?

    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.gui.bonjour", qos: .utility)
    private var browser: NWBrowser?
    /// Passive `_device-info._tcp` browser collecting zero-auth `model=...` TXT records.
    private var deviceInfoBrowser: NWBrowser?
    private var generation: UInt64 = 0
    private var serversByID: [String: BonjourAFPServer] = [:]
    private var endpointsByID: [String: NWEndpoint] = [:]
    /// Map of lowercased Bonjour service name -> `model=...` TXT value from `_device-info._tcp`.
    private var deviceModelsByName: [String: String] = [:]
    private var probeTasks: [String: Task<Void, Never>] = [:]

    // MARK: - Lifecycle

    func start() {
        guard browser == nil else { return }

        generation &+= 1
        let gen = generation
        serversByID = [:]
        endpointsByID = [:]
        deviceModelsByName = [:]
        cancelAllProbeTasks()

        let descriptor = NWBrowser.Descriptor.bonjour(type: Self.serviceType, domain: nil)
        let parameters = NWParameters.tcp
        let newBrowser = NWBrowser(for: descriptor, using: parameters)
        browser = newBrowser
        isBrowsing = true

        newBrowser.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                switch newState {
                case .ready:
                    self.isBrowsing = true
                    self.onUpdate?()
                case .failed(let error):
                    self.logger.warning("Bonjour browser failed: \(error.localizedDescription)")
                    self.isBrowsing = false
                    self.browser?.cancel()
                    self.browser = nil
                    self.onUpdate?()
                case .cancelled:
                    self.isBrowsing = false
                    self.onUpdate?()
                default:
                    break
                }
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.handleBrowseResults(results, generation: gen)
            }
        }

        newBrowser.start(queue: queue)

        // Passive `_device-info._tcp` browser with TXT records enabled (RFC 6763 §6) so
        // Mac OS X hosts expose their hardware model identifier (`PowerMac3,6`, `PowerMac10,1`, etc.)
        // with zero authentication.
        let devInfoDescriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: Self.deviceInfoServiceType,
            domain: nil
        )
        let devInfoBrowser = NWBrowser(for: devInfoDescriptor, using: NWParameters.tcp)
        deviceInfoBrowser = devInfoBrowser
        devInfoBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.handleDeviceInfoResults(results)
            }
        }
        devInfoBrowser.start(queue: queue)

        recomputePublished()
    }

    func stop() {
        generation &+= 1
        cancelAllProbeTasks()
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        deviceInfoBrowser?.stateUpdateHandler = nil
        deviceInfoBrowser?.browseResultsChangedHandler = nil
        deviceInfoBrowser?.cancel()
        deviceInfoBrowser = nil
        isBrowsing = false
    }

    func clearResults() {
        cancelAllProbeTasks()
        serversByID = [:]
        endpointsByID = [:]
        deviceModelsByName = [:]
        servers = []
        onUpdate?()
    }

    /// Populate deterministic demo Bonjour AFP servers for automated UI screenshot capture.
    func seedDemo(servers demoServers: [BonjourAFPServer]) {
        stop()
        serversByID = [:]
        endpointsByID = [:]
        for srv in demoServers {
            serversByID[srv.id] = srv
        }
        isBrowsing = true
        recomputePublished()
    }

    /// Resolve a Bonjour server's host and port on demand (for clicks arriving
    /// before the asynchronous initial probe has finished).
    func resolveEndpoint(for serverID: String) async -> (host: String, port: UInt16)? {
        if let existing = serversByID[serverID],
           let host = existing.resolvedHost, !host.isEmpty {
            return (host, existing.port)
        }
        guard let endpoint = endpointsByID[serverID] else { return nil }
        guard let resolved = await Self.resolveHostPort(
            endpoint: endpoint,
            queue: queue,
            timeout: Self.probeTimeout
        ) else {
            return nil
        }

        if var current = serversByID[serverID] {
            current.resolvedHost = resolved.host
            current.port = resolved.port
            serversByID[serverID] = current
            recomputePublished()
        }
        return resolved
    }

    // MARK: - Browse Result Handling

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, generation gen: UInt64) {
        var seenIDs = Set<String>()

        for result in results {
            guard case .service(let name, _, let domain, _) = result.endpoint else {
                continue
            }
            let id = "\(name)|\(domain)"
            seenIDs.insert(id)

            if serversByID[id] == nil {
                let initial = BonjourAFPServer(
                    id: id,
                    serviceName: name,
                    domain: domain,
                    resolvedHost: nil,
                    port: 548,
                    serverName: nil,
                    machineType: nil,
                    deviceModel: deviceModelsByName[name.lowercased()],
                    supportedUAMs: [],
                    supportedAFPVersions: [],
                    serverSignature: nil,
                    hasCompatibleUAM: true,
                    incompatibilityReason: nil
                )
                serversByID[id] = initial
                endpointsByID[id] = result.endpoint
                startProbe(for: id, endpoint: result.endpoint, generation: gen)
            } else if endpointsByID[id] == nil {
                endpointsByID[id] = result.endpoint
            }
        }

        // Remove services that disappeared from Bonjour
        for existingID in Array(serversByID.keys) where !seenIDs.contains(existingID) {
            probeTasks.removeValue(forKey: existingID)?.cancel()
            serversByID.removeValue(forKey: existingID)
            endpointsByID.removeValue(forKey: existingID)
        }

        recomputePublished()
    }

    /// Passively ingests `_device-info._tcp` TXT records (`model=...`) and attaches
    /// discovered hardware identifiers to matching AFP-over-TCP servers.
    private func handleDeviceInfoResults(_ results: Set<NWBrowser.Result>) {
        var nextModels: [String: String] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            guard case .bonjour(let txtRecord) = result.metadata else { continue }
            if let model = VintageHardwareIconCatalog.extractBonjourModel(fromTXTDictionary: txtRecord.dictionary) {
                nextModels[name.lowercased()] = model
            }
        }
        guard nextModels != deviceModelsByName else { return }
        deviceModelsByName = nextModels

        var changed = false
        for (id, var server) in serversByID {
            let matched = deviceModelsByName[server.serviceName.lowercased()]
                ?? server.serverName.flatMap { deviceModelsByName[$0.lowercased()] }
            if server.deviceModel != matched {
                server.deviceModel = matched
                serversByID[id] = server
                changed = true
            }
        }
        if changed {
            recomputePublished()
        }
    }

    /// Looks up a passively discovered `_device-info._tcp` model identifier by Bonjour host/service name.
    func deviceModel(forHostName name: String) -> String? {
        deviceModelsByName[name.lowercased()]
    }

    private func startProbe(for id: String, endpoint: NWEndpoint, generation gen: UInt64) {
        probeTasks[id]?.cancel()
        let probeQueue = queue
        probeTasks[id] = Task { [weak self] in
            guard let outcome = await ServerProbes.shared.run({
                await Self.probeEndpoint(endpoint, queue: probeQueue)
            }), !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == gen else { return }
                self.probeTasks.removeValue(forKey: id)
                guard var server = self.serversByID[id] else { return }

                if let host = outcome.resolvedHost, !host.isEmpty {
                    server.resolvedHost = host
                    server.port = outcome.port
                }

                if outcome.didParseServerInfo {
                    if let probedName = outcome.serverName, !probedName.isEmpty, probedName != "Unknown" {
                        server.serverName = probedName
                        if server.deviceModel == nil, let matched = self.deviceModelsByName[probedName.lowercased()] {
                            server.deviceModel = matched
                        }
                    }
                    if let mt = outcome.machineType, !mt.isEmpty {
                        server.machineType = mt
                    }
                    server.supportedUAMs = outcome.supportedUAMs
                    server.supportedAFPVersions = outcome.supportedAFPVersions
                    server.serverSignature = outcome.serverSignature

                    let compat = BonjourAFPServer.evaluateUAMCompatibility(supportedUAMs: outcome.supportedUAMs)
                    server.hasCompatibleUAM = compat.compatible
                    server.incompatibilityReason = compat.reason
                }

                self.serversByID[id] = server
                self.recomputePublished()
            }
        }
    }

    private func cancelAllProbeTasks() {
        for task in probeTasks.values {
            task.cancel()
        }
        probeTasks.removeAll()
    }

    private func recomputePublished() {
        servers = serversByID.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            let svcCmp = a.serviceName.localizedCaseInsensitiveCompare(b.serviceName)
            if svcCmp != .orderedSame { return svcCmp == .orderedAscending }
            return a.id < b.id
        }
        onUpdate?()
    }

    // MARK: - Asynchronous DSI GetStatus Probe (nonisolated)

    private nonisolated static func probeEndpoint(
        _ endpoint: NWEndpoint,
        queue: DispatchQueue
    ) async -> BonjourProbeOutcome {
        var outcome = BonjourProbeOutcome(
            resolvedHost: nil,
            port: 548,
            serverName: nil,
            machineType: nil,
            supportedUAMs: [],
            supportedAFPVersions: [],
            serverSignature: nil,
            didParseServerInfo: false
        )

        guard let connected = try? await openConnection(
            to: endpoint,
            parameters: .tcp,
            queue: queue,
            timeout: probeTimeout
        ) else {
            return outcome
        }

        let connection = connected.connection
        outcome.resolvedHost = connected.host
        outcome.port = connected.port

        do {
            let statusPayload = try await performDSIGetStatus(on: connection, timeout: probeTimeout)
            connection.cancel()

            let info = try AFPServerInfo(data: statusPayload)
            let probed = AFPServerProbeResult(info: info, transportKind: .tcp)
            outcome.serverName = probed.preferredDisplayName
            outcome.machineType = probed.machineType
            outcome.supportedUAMs = probed.supportedUAMs
            outcome.supportedAFPVersions = probed.afpVersions
            outcome.serverSignature = probed.serverSignature
            outcome.didParseServerInfo = true
        } catch {
            connection.cancel()
        }

        // Prefer IPv4 when a dual-stack host initially connected over IPv6.
        if !connected.isIPv4, !Task.isCancelled {
            if let v4 = await tryResolveIPv4(endpoint: endpoint, queue: queue) {
                outcome.resolvedHost = v4.host
                outcome.port = v4.port
            }
        }

        return outcome
    }

    private nonisolated static func resolveHostPort(
        endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeout: Duration
    ) async -> (host: String, port: UInt16)? {
        guard let connected = try? await openConnection(
            to: endpoint,
            parameters: .tcp,
            queue: queue,
            timeout: timeout
        ) else {
            return nil
        }
        connected.connection.cancel()

        if !connected.isIPv4, !Task.isCancelled,
           let v4 = await tryResolveIPv4(endpoint: endpoint, queue: queue) {
            return v4
        }

        guard let host = connected.host, !host.isEmpty else { return nil }
        return (host, connected.port)
    }

    private nonisolated static func tryResolveIPv4(
        endpoint: NWEndpoint,
        queue: DispatchQueue
    ) async -> (host: String, port: UInt16)? {
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        guard let connected = try? await openConnection(
            to: endpoint,
            parameters: params,
            queue: queue,
            timeout: ipv4PreferenceTimeout
        ) else {
            return nil
        }
        connected.connection.cancel()
        guard connected.isIPv4, let host = connected.host, !host.isEmpty else {
            return nil
        }
        return (host, connected.port)
    }

    private struct ConnectedProbe: @unchecked Sendable {
        let connection: NWConnection
        let host: String?
        let port: UInt16
        let isIPv4: Bool
    }

    private nonisolated static func openConnection(
        to endpoint: NWEndpoint,
        parameters: NWParameters,
        queue: DispatchQueue,
        timeout: Duration
    ) async throws -> ConnectedProbe {
        let connection = NWConnection(to: endpoint, using: parameters)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = OnceContinuation<ConnectedProbe>(continuation)
                // A ready connection is handed off to the status probe. Cancelling
                // its deadline must not also cancel the connection.
                let timeoutTask = Task {
                    try await Task.sleep(for: timeout)
                    connection.cancel()
                    once.resume(throwing: BonjourProbeError.timeout)
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timeoutTask.cancel()
                        connection.stateUpdateHandler = nil
                        let extracted = extractHostPort(from: connection.currentPath)
                        let result = ConnectedProbe(
                            connection: connection,
                            host: extracted?.host,
                            port: extracted?.port ?? 548,
                            isIPv4: extracted?.isIPv4 ?? false
                        )
                        once.resume(returning: result)
                    case .failed(let error):
                        timeoutTask.cancel()
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        once.resume(throwing: error)
                    case .cancelled:
                        timeoutTask.cancel()
                        connection.stateUpdateHandler = nil
                        once.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private nonisolated static func performDSIGetStatus(
        on connection: NWConnection,
        timeout: Duration
    ) async throws -> Data {
        let requestID: UInt16 = 1
        let packet = DSIPacketBuilder.getStatusPacket(requestID: requestID)

        let timeoutTask = Task {
            try await Task.sleep(for: timeout)
            connection.cancel()
        }
        defer { timeoutTask.cancel() }

        try await sendAll(packet, on: connection)

        var framer = DSIFramer()
        while !Task.isCancelled {
            let chunk = try await receiveChunk(on: connection)
            if chunk.isEmpty {
                throw BonjourProbeError.connectionClosed
            }
            let packets = try framer.feed(chunk)
            for reply in packets {
                if reply.header.isReply && reply.header.command == .getStatus {
                    guard reply.header.errorCode == 0 else {
                        throw BonjourProbeError.invalidReply
                    }
                    return reply.payload
                }
            }
        }
        throw CancellationError()
    }

    private nonisolated static func sendAll(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceContinuation<Void>(continuation)
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    once.resume(throwing: error)
                } else {
                    once.resume(returning: ())
                }
            })
        }
    }

    private nonisolated static func receiveChunk(on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = OnceContinuation<Data>(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
                if let error {
                    once.resume(throwing: error)
                    return
                }
                if let content, !content.isEmpty {
                    once.resume(returning: content)
                } else if isComplete {
                    once.resume(returning: Data())
                } else {
                    once.resume(throwing: BonjourProbeError.connectionClosed)
                }
            }
        }
    }

    // MARK: - Endpoint Address Formatting

    private nonisolated static func extractHostPort(
        from path: NWPath?
    ) -> (host: String, port: UInt16, isIPv4: Bool)? {
        guard let endpoint = path?.remoteEndpoint else { return nil }
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let portValue = port.rawValue == 0 ? 548 : port.rawValue

        switch host {
        case .ipv4(let v4):
            let bytes = [UInt8](v4.rawValue)
            guard bytes.count == 4 else { return nil }
            return ("\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])", portValue, true)

        case .ipv6(let v6):
            // Unwrap IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) to plain IPv4
            if let v4 = v6.asIPv4 {
                let bytes = [UInt8](v4.rawValue)
                if bytes.count == 4 {
                    return ("\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])", portValue, true)
                }
            }
            guard let ipStr = formatIPv6(v6.rawValue) else { return nil }
            if v6.isLinkLocal {
                let ifaceName = v6.interface?.name ?? path?.availableInterfaces.first?.name
                if let ifaceName, !ifaceName.isEmpty {
                    return ("\(ipStr)%\(ifaceName)", portValue, false)
                }
            }
            return (ipStr, portValue, false)

        case .name(let hostname, _):
            guard !hostname.isEmpty else { return nil }
            return (hostname, portValue, false)

        @unknown default:
            return nil
        }
    }

    private nonisolated static func formatIPv6(_ rawValue: Data) -> String? {
        guard rawValue.count == 16 else { return nil }
        var addr = in6_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dst in
            rawValue.copyBytes(to: dst)
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        let utf8Bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: utf8Bytes, as: UTF8.self)
    }
}
#else
/// Finds AFP servers with Bonjour.
@MainActor
final class BonjourAFPBrowser {
    @State var isBrowsing: Bool = false
    @State var servers: [BonjourAFPServer] = []
    var onUpdate: (() -> Void)?

    func start() {}
    func stop() { isBrowsing = false }
    func clearResults() { servers = [] }
    func seedDemo(servers demoServers: [BonjourAFPServer]) {
        servers = demoServers
        onUpdate?()
    }
    func resolveEndpoint(for serverID: String) async -> (host: String, port: UInt16)? {
        guard let server = servers.first(where: { $0.id == serverID }),
              let host = server.resolvedHost else {
            return nil
        }
        return (host, server.port)
    }

    func deviceModel(forHostName name: String) -> String? {
        servers.first { $0.serviceName.caseInsensitiveCompare(name) == .orderedSame }?.deviceModel
    }
}
#endif
