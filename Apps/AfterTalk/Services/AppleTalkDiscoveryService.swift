// AppleTalkDiscoveryService.swift
// AfterTalk
//
// Service for discovering AppleTalk servers via NBP (Name Binding Protocol)

import Foundation
import AppleTalkCore
import AFPProtocol
import Logging

/// Service that discovers AppleTalk servers on the network using NBP
@MainActor
class AppleTalkDiscoveryService: ObservableObject {
    private let logger = Logger(label: "com.codebutler.aftertalk.app.discovery")

    // MARK: - Published State

    /// Available network interfaces for AppleTalk
    @Published private(set) var availableInterfaces: [NetworkInterface] = []

    /// Currently selected interface
    @Published var selectedInterface: String? {
        didSet {
            if oldValue != selectedInterface {
                // Restart discovery on new interface
                if isDiscovering {
                    Task {
                        await stopDiscovery()
                        await startDiscovery()
                    }
                }
            }
        }
    }

    /// Discovered servers
    @Published private(set) var discoveredServers: [DiscoveredServer] = []

    /// Whether discovery is currently running
    @Published private(set) var isDiscovering = false

    /// Error message if discovery failed
    @Published var errorMessage: String?

    // MARK: - Private State

    private var discoveryTask: Task<Void, Never>?
    private var statusQueryTasks: [String: Task<Void, Never>] = [:]
    private var io: AppleTalkDatagramIO?

    /// Servers currently being queried for GetStatus
    private var pendingStatusQueries: Set<String> = []

    /// Timeout before marking server as unavailable
    private let unavailableTimeout: TimeInterval = 10.0

    /// Timeout before removing server from list
    private let removeTimeout: TimeInterval = 30.0

    // MARK: - Initialization

    init() {
        refreshInterfaces()
    }

    // MARK: - Interface Management

    /// Refresh the list of available network interfaces
    func refreshInterfaces() {
        let interfaceNames = PlatformFactory.activeEthernetInterfaces()
        let defaultInterface = PlatformFactory.defaultEthernetInterface()

        availableInterfaces = interfaceNames.map { name in
            NetworkInterface(
                name: name,
                isDefault: name == defaultInterface
            )
        }

        // Auto-select default interface if none selected
        if selectedInterface == nil {
            selectedInterface = defaultInterface ?? interfaceNames.first
        }

        logger.info("Found \(interfaceNames.count) interfaces, default: \(defaultInterface ?? "none")")
    }

    // MARK: - Discovery Control

    /// Start discovering servers on the selected interface
    func startDiscovery() async {
        guard !isDiscovering else {
            logger.warning("Discovery already running")
            return
        }

        guard let interface = selectedInterface else {
            errorMessage = "No interface selected"
            return
        }

        logger.info("Starting discovery on \(interface)")
        isDiscovering = true
        errorMessage = nil

        discoveryTask = Task {
            await runDiscoveryLoop(interface: interface)
        }
    }

    /// Stop discovering servers
    func stopDiscovery() async {
        guard isDiscovering else { return }

        logger.info("Stopping discovery")
        discoveryTask?.cancel()
        discoveryTask = nil

        for (_, task) in statusQueryTasks {
            task.cancel()
        }
        statusQueryTasks.removeAll()
        pendingStatusQueries.removeAll()

        await io?.close()
        io = nil

        isDiscovering = false
    }

    /// Toggle discovery on/off
    func toggleDiscovery() async {
        if isDiscovering {
            await stopDiscovery()
        } else {
            await startDiscovery()
        }
    }

    // MARK: - Discovery Loop

    private func runDiscoveryLoop(interface: String) async {
        do {
            // Create I/O service
            let localIO = LocalAppleTalkService()
            self.io = localIO

            // Open interface
            try await localIO.open(interface: interface, promiscuous: true)

            // Acquire local AppleTalk address
            let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: localIO)
            try await localIO.setLocalAddress(network: localAddress.network, node: localAddress.node)

            logger.info("Acquired address \(localAddress.network).\(localAddress.node) on \(interface)")

            // Build NBP lookup packet
            let nbpRequest = NBPBuilder.lookupPacket(
                object: "=",
                type: "AFPServer",
                zone: "*",
                id: UInt8.random(in: 1...255),
                address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
            )

            // Track servers: key -> server
            var servers: [String: DiscoveredServer] = [:]
            var lastLookup = Date.distantPast
            var lastUpdate = Date.distantPast

            // Discovery loop
            while !Task.isCancelled {
                // Send NBP lookup every 2 seconds
                if Date().timeIntervalSince(lastLookup) >= 2.0 {
                    // Send to both net 0 broadcast and local net broadcast
                    try await localIO.sendDDP(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    try await localIO.sendDDP(
                        destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                        sourceSocket: 0x20,
                        protocolType: DDPConstants.protocolNBP,
                        payload: nbpRequest
                    )
                    lastLookup = Date()
                }

                // Read incoming packets (non-blocking due to BPF timeout)
                if let datagram = try await localIO.readDDP() {
                    if datagram.protocolType == DDPConstants.protocolNBP {
                        let tuples = NBPParser.parseLookupReply(datagram.payload)
                        for tuple in tuples {
                            let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                            let isNewServer = servers[key] == nil

                            let server = DiscoveredServer(
                                object: tuple.object,
                                type: tuple.type,
                                zone: tuple.zone,
                                network: tuple.network,
                                node: tuple.node,
                                socket: tuple.socket,
                                tcpAddresses: servers[key]?.tcpAddresses ?? [],
                                lastSeen: Date(),
                                isUnavailable: false
                            )
                            servers[key] = server

                            // Query GetStatus for new servers to get TCP addresses
                            if isNewServer && !pendingStatusQueries.contains(key) {
                                pendingStatusQueries.insert(key)
                                let statusTask = Task {
                                    let tcpAddresses = await self.fetchTCPAddresses(
                                        serverAddress: AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket),
                                        localNode: localAddress.node,
                                        interface: interface
                                    )
                                    await MainActor.run {
                                        self.pendingStatusQueries.remove(key)
                                        self.statusQueryTasks.removeValue(forKey: key)
                                        if var existing = servers[key] {
                                            existing.tcpAddresses = tcpAddresses
                                            servers[key] = existing
                                        }
                                    }
                                }
                                statusQueryTasks[key] = statusTask
                            }
                        }
                    }
                } else {
                    // Pace polling when no packet is queued to prevent 100% CPU busy-spin
                    try await Task.sleep(nanoseconds: 10_000_000)
                }

                // Update published state every 0.5 seconds
                if Date().timeIntervalSince(lastUpdate) >= 0.5 {
                    let now = Date()

                    // Check for servers that became unavailable or should be removed
                    for (key, server) in servers {
                        let elapsed = now.timeIntervalSince(server.lastSeen)
                        if elapsed >= removeTimeout {
                            servers.removeValue(forKey: key)
                            pendingStatusQueries.remove(key)
                        } else if elapsed >= unavailableTimeout && !server.isUnavailable {
                            var updated = server
                            updated.isUnavailable = true
                            servers[key] = updated
                        }
                    }

                    // Update published list (sorted by name)
                    let sorted = servers.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
                    if sorted != discoveredServers {
                        discoveredServers = sorted
                    }

                    lastUpdate = now
                }
            }

        } catch is CancellationError {
            logger.info("Discovery cancelled")
        } catch {
            logger.error("Discovery error: \(error.localizedDescription)")
            await MainActor.run {
                self.errorMessage = error.localizedDescription
                self.isDiscovering = false
            }
        }
    }

    // MARK: - GetStatus Query

    /// Fetch TCP addresses from a server via AFP GetStatus
    private func fetchTCPAddresses(
        serverAddress: AppleTalkAddress,
        localNode: UInt8,
        interface: String
    ) async -> [String] {
        let statusIO = LocalAppleTalkService()
        var dispatcher: AppleTalkPacketDispatcher?
        do {
            try await statusIO.open(interface: interface, promiscuous: true)
            try await statusIO.setLocalAddress(network: serverAddress.network, node: localNode)

            let sourceSocket: UInt8 = 0x21
            let packetDispatcher = AppleTalkPacketDispatcher(io: statusIO, sourceSocket: sourceSocket)
            dispatcher = packetDispatcher
            await packetDispatcher.setLocalNode(localNode)
            await packetDispatcher.setServerNode(serverAddress.node)
            await packetDispatcher.start()

            let aspClient = ASPClient(dispatcher: packetDispatcher, serverSLS: serverAddress, sourceSocket: sourceSocket)
            let statusData = try await aspClient.getStatus()

            await packetDispatcher.stop()
            await statusIO.close()

            let info = try AFPServerInfo(data: statusData)
            return info.networkAddresses.compactMap { addr -> String? in
                switch addr {
                case .ip(let ip, let port):
                    if let port, port != 548 {
                        return "\(ip):\(port)"
                    }
                    return ip
                case .dns(let name):
                    return name
                case .ipv6, .unknown:
                    return nil
                }
            }
        } catch {
            if let d = dispatcher {
                await d.stop()
            }
            await statusIO.close()
            logger.debug("GetStatus failed for \(serverAddress.network).\(serverAddress.node).\(serverAddress.socket): \(error.localizedDescription)")
            return []
        }
    }
}

// MARK: - Network Interface Model

struct NetworkInterface: Identifiable, Hashable {
    var id: String { name }

    let name: String
    let isDefault: Bool

    var displayName: String {
        if isDefault {
            return "\(name) (default)"
        }
        return name
    }
}
