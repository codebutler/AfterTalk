// ANACommand.swift
// AfterTalkCLI
//
// Authentic Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
// `NetCommander` admin CLI (`aft ana`) over BOTH:
// - AppleTalk DDP (`--transport ethertalk`, static socket 0x27, DDP type 0xAF, NBP "MLS 2.0")
// - IPv4 UDP (`--transport udp`, port 3283 / 0x0CD3)
//
// Subcommands:
// - `aft ana list`                     Discover via NBP "MLS 2.0" (DDP) or 0x15->0x06 (UDP 3283)
// - `aft ana status <host>`            Unauthenticated 0x14->0x01 226 B workstation status beacon
// - `aft ana info <host>`              Fetch hardware & software inventory report (0x16 / 0x01 / 0x23)
// - `aft ana message <host> <text>`    Send administrator text message dialog (0x1E)
// - `aft ana chat <host>`              Real-time two-way Text Chat session (0x35/0x36)
// - `aft ana lock <host>`              Engage Screen Curtain with optional message (0x1F)
// - `aft ana unlock <host>`            Release Screen Curtain (0x1F)
// - `aft ana launch <host> <app>`      Open/launch an application or item (0x42)
// - `aft ana empty-trash <host>`       Empty the workstation Trash (0x26)
// - `aft ana logout <host>`            Log out the current workstation user (0x41)
// - `aft ana restart <host>`           Remotely restart (0x3D action 1/3)
// - `aft ana shutdown <host>`          Remotely shut down (0x3D action 2/4)
// - `aft ana sleep <host>`             Put the workstation to sleep (0x3D action 6)
// - `aft ana wake <host>`              Wake the workstation (0x3D action 5)
// - `aft ana wol <mac>`                Send 0x1388 Wake-on-LAN magic packet over UDP 3283
// - `aft ana ping <host>`              Measure round-trip latency via 0x2D->0x2E echo

import ArgumentParser
import Foundation
import AppleTalkCore
import AFPProtocol
import AppleNetworkAssistant
import Shared
import AFPSession

struct ANACommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ana",
        abstract: "Apple Network Assistant (ANA 3.6–4.0) & ARD 1.0–1.2 NetCommander administration (DDP 0x27 & UDP 3283)",
        subcommands: [
            List.self,
            Status.self,
            Privileges.self,
            Info.self,
            Message.self,
            Chat.self,
            Lock.self,
            Unlock.self,
            Launch.self,
            Copy.self,
            Quit.self,
            Rename.self,
            EmptyTrash.self,
            Logout.self,
            Restart.self,
            Shutdown.self,
            Sleep.self,
            Wake.self,
            WakeOnLAN.self,
            Ping.self,
            Observe.self,
            Input.self,
            ShareScreen.self,
            Announce.self,
            Talk.self,
        ]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - Shared Transport & Authentication Options

    enum CLITransportMode: String, ExpressibleByArgument, CaseIterable {
        case ethertalk
        case udp
    }

    struct TransportOptions: ParsableArguments {
        @Option(name: .long, help: "Transport protocol: 'ethertalk' (AppleTalk DDP socket 0x27, NBP 'MLS 2.0') or 'udp' (IPv4 UDP port 3283)")
        var transport: CLITransportMode = .ethertalk

        @Option(name: [.short, .long], help: "AppleTalk interface (e.g. en0, vmenet0, ltoudp, aurp://host:port, tashtalk@/dev/...)")
        var interface: String?

        @Flag(name: .long, help: "Use LocalTalk over UDP (LToUDP, 239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-...)")
        var serialDevice: String?

        @Option(name: .long, help: "AURP exterior router peer (host or host:port)")
        var aurp: String?

        @Option(name: .long, help: "AppleTalk zone for NBP 'MLS 2.0' lookup (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "UDP port for --transport udp (default: 3283)")
        var port: UInt16 = ANAConstants.udpPort

        @Option(name: .long, help: "Network timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        func makeDatagramIO(globalOptions: GlobalOptions, localSocket: UInt8) throws -> (io: any AppleTalkDatagramIO, spec: String, displayInterface: String) {
            if let serial = serialDevice?.trimmingCharacters(in: .whitespacesAndNewlines), !serial.isEmpty {
                let spec = TashTalkConstants.interfaceString(device: serial)
                return (TashTalkService(devicePath: serial), spec, spec)
            }
            if ltoudp {
                let spec = LToUDPConstants.interfaceString()
                return (LToUDPService(), spec, spec)
            }
            if let peer = aurp?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty {
                let raw = peer.lowercased().hasPrefix(AURPConstants.interfacePrefix) ? peer : "aurp://\(peer)"
                guard let parsed = AURPConstants.parseSpec(raw) else {
                    throw ValidationError("Invalid --aurp peer '\(peer)'. Expected host or host:port.")
                }
                let spec = AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
                return (
                    AURPTunnelService(
                        peerHost: parsed.peerHost,
                        peerPort: parsed.peerPort,
                        localPort: parsed.localPort
                    ),
                    spec,
                    spec
                )
            }

            let rawIface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowerIface = rawIface.lowercased()
            if TashTalkConstants.isTashTalkInterface(rawIface),
               let devPath = TashTalkConstants.parseSpec(rawIface) {
                let spec = TashTalkConstants.interfaceString(device: devPath)
                return (TashTalkService(devicePath: devPath), spec, spec)
            }
            if lowerIface == "ltoudp" || lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
                let parsed = lowerIface == "ltoudp" ? nil : LToUDPConstants.parseSpec(rawIface)
                let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
                let port = parsed?.port ?? LToUDPConstants.defaultPort
                let spec = LToUDPConstants.interfaceString(group: group, port: port)
                return (LToUDPService(group: group, port: port), spec, spec)
            }
            if lowerIface.hasPrefix(AURPConstants.interfacePrefix) {
                guard let parsed = AURPConstants.parseSpec(rawIface) else {
                    throw ValidationError("Invalid AURP interface '\(rawIface)'.")
                }
                let spec = AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
                return (
                    AURPTunnelService(
                        peerHost: parsed.peerHost,
                        peerPort: parsed.peerPort,
                        localPort: parsed.localPort
                    ),
                    spec,
                    spec
                )
            }

            let effectiveInterface = rawIface.isEmpty ? NetworkInterfaces.defaultEthernetInterface() : rawIface
            let io: any AppleTalkDatagramIO
            #if os(macOS)
            if globalOptions.mode == .xpc {
                io = XPCDDPDatagramIO(socket: localSocket)
            } else {
                io = LocalAppleTalkService()
            }
            #else
            io = LocalAppleTalkService()
            #endif
            let openSpec = globalOptions.receiveInterface.map { "\(effectiveInterface),\($0)" } ?? effectiveInterface
            return (io, openSpec, effectiveInterface)
        }
    }

    struct AuthOptions: ParsableArguments {
        @Option(name: [.short, .long], help: "Username for Mac OS X ARD 1.0/1.2 DHEX authentication. Leave it out for Classic Mac OS, which has no user names")
        var user: String = ""

        @Flag(name: .long, help: "Read ANA/ARD administrator password from standard input (Classic default is 'xyzzy')")
        var passwordStdin: Bool = false

        @Option(name: .long, help: "This computer's name, as shown to the workstation's user in messages and Text Chat")
        var adminName: String = "AfterTalk"

        func resolvePassword() async throws -> String {
            if passwordStdin {
                guard let line = await TerminalHelpers.readLineAsync(strippingNewline: true) else {
                    throw ValidationError("--password-stdin specified, but no password was received on stdin.")
                }
                return line
            }
            if let env = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                return env
            }
            return ANAConstants.defaultClassicPassword
        }
    }

    // MARK: - Connection Helper (DDP 0x27/0xAF & UDP 3283)

    internal static func withConnectedSession<T>(
        host: String,
        transport: TransportOptions,
        auth: AuthOptions,
        globalOptions: GlobalOptions,
        body: (ANASession) async throws -> T
    ) async throws -> T {
        let password = try await auth.resolvePassword()
        let timeoutDuration = Duration.milliseconds(max(1000, Int(transport.timeout * 1000)))

        if transport.transport == .udp {
            let session = try await ANAClient.connectUDP(
                host: host,
                port: transport.port,
                username: auth.user,
                password: password,
                adminName: auth.adminName,
                requestTimeout: timeoutDuration
            )
            do {
                let result = try await body(session)
                await session.disconnect()
                return result
            } catch {
                await session.disconnect()
                throw error
            }
        }

        // AppleTalk DDP transport on authentic static socket 0x27 (39) with DDP type 0xAF (175).
        let localSocket: UInt8 = ANAConstants.ddpSocket
        let (io, openSpec, displayIface) = try transport.makeDatagramIO(
            globalOptions: globalOptions,
            localSocket: localSocket
        )
        try await io.open(interface: openSpec, promiscuous: true)

        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: openSpec,
                io: io,
                replySocket: localSocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let boundLocal = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: localSocket)

            let endpoint: ANAClientEndpoint
            if let parsed = try? AddressParser.parseAddress(host) {
                let resolvedSock = parsed.socket != 0 ? parsed.socket : ANAConstants.ddpSocket
                endpoint = ANAClientEndpoint(
                    name: host,
                    nbpType: ANAConstants.primaryNBPType,
                    zone: transport.zone,
                    address: AppleTalkAddress(network: parsed.network, node: parsed.node, socket: resolvedSock),
                    interface: displayIface
                )
            } else {
                let discovered = try await ANAClient.discoverClients(
                    io: io,
                    localAddress: boundLocal,
                    replySocket: localSocket,
                    router: discovery.router,
                    zones: discovery.zones,
                    targetZone: transport.zone == "*" ? nil : transport.zone,
                    interface: displayIface,
                    timeout: .milliseconds(max(400, Int(transport.timeout * 1000)))
                )
                guard let match = discovered.first(where: {
                    AppleTalkNameCodec.equalsCaseInsensitive($0.name, host) || $0.addressString == host
                }) else {
                    throw ValidationError(
                        "Could not find ANA client '\(host)' (MLS 2.0) on \(displayIface). Run 'aft ana list' first."
                    )
                }
                endpoint = match
            }

            let session = try await ANAClient.connect(
                to: endpoint,
                over: io,
                localAddress: boundLocal,
                username: auth.user,
                password: password,
                adminName: auth.adminName,
                requestTimeout: timeoutDuration,
                closeIOOnTeardown: false
            )
            do {
                let result = try await body(session)
                await session.disconnect()
                await io.close()
                return result
            } catch {
                await session.disconnect()
                await io.close()
                throw error
            }
        } catch {
            await io.close()
            throw error
        }
    }

    // MARK: - aft ana list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Discover ANA/ARD workstations via AppleTalk NBP ('MLS 2.0') or UDP 3283 (0x15->0x06)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions

        @Flag(name: .long, help: "Search all AppleTalk zones via ZIP GetZoneList (ethertalk only)")
        var allZones: Bool = false

        @Option(name: .long, help: "Target IPv4 host or broadcast address for --transport udp (default: 255.255.255.255)")
        var target: String = "255.255.255.255"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            if transport.transport == .udp {
                let found = try await ANAClient.discoverUDPClients(
                    targetHost: target,
                    port: transport.port,
                    immediate: true,
                    timeout: .milliseconds(max(400, Int(transport.timeout * 1000)))
                )
                if found.isEmpty {
                    printLine("No ANA/ARD workstations responded on UDP \(target):\(transport.port).")
                    return
                }
                print("Computer                         IP Address        Subnet Mask")
                print("-------------------------------  ----------------  ----------------")
                for (ep, disc) in found {
                    let namePad = ep.name.padding(toLength: 31, withPad: " ", startingAt: 0)
                    let ipPad = ep.addressString.padding(toLength: 16, withPad: " ", startingAt: 0)
                    printLine("\(namePad)  \(ipPad)  \(ANANetAddress.formatIPv4(disc.subnetMask))")
                }
                return
            }

            let localSocket: UInt8 = ANAConstants.ddpSocket
            let (io, openSpec, displayIface) = try transport.makeDatagramIO(
                globalOptions: parent.root.globalOptions,
                localSocket: localSocket
            )
            try await io.open(interface: openSpec, promiscuous: true)
            defer { Task { await io.close() } }

            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: openSpec,
                io: io,
                replySocket: localSocket,
                fetchZoneList: allZones,
                probeTimeout: .milliseconds(350)
            )

            let targetZone: String? = allZones ? nil : transport.zone
            let clients = try await ANAClient.discoverClients(
                io: io,
                localAddress: localAddr,
                replySocket: localSocket,
                router: discovery.router,
                zones: discovery.zones,
                targetZone: targetZone,
                interface: displayIface,
                timeout: .milliseconds(max(400, Int(transport.timeout * 1000)))
            )

            if clients.isEmpty {
                printLine("No Apple Network Assistant ('MLS 2.0') clients found on \(displayIface).")
                return
            }

            let entities = clients.compactMap { ep -> NBPZoneEntity? in
                guard let addr = ep.appleTalkAddress else { return nil }
                return NBPZoneEntity(
                    object: ep.name,
                    type: ep.nbpType,
                    zone: ep.zone,
                    network: addr.network,
                    node: addr.node,
                    socket: addr.socket,
                    interface: ep.interface
                )
            }
            print(NBPDiscoverFormatter.formatTable(entities: entities))
        }
    }

    // MARK: - aft ana status <host>

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Poll unauthenticated 0x14->0x01 workstation status beacon (226 B)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions

        @Argument(help: "Workstation IPv4 address (for --transport udp) or AppleTalk NBP name / net.node.socket")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let timeoutDur = Duration.milliseconds(max(1000, Int(transport.timeout * 1000)))
            let status: ANAWorkstationStatus
            if transport.transport == .udp {
                status = try await ANAClient.pollStatusUDP(host: host, port: transport.port, timeout: timeoutDur)
            } else {
                // Over DDP, authenticate-free status poll uses a raw DDP socket on 0x27.
                let localSocket = ANAConstants.ddpSocket
                let (io, openSpec, displayIface) = try transport.makeDatagramIO(
                    globalOptions: parent.root.globalOptions,
                    localSocket: localSocket
                )
                try await io.open(interface: openSpec, promiscuous: true)
                defer { Task { await io.close() } }
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: openSpec, io: io, replySocket: localSocket, fetchZoneList: false
                )
                let boundLocal = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: localSocket)
                let targetAddr: AppleTalkAddress
                if let parsed = try? AddressParser.parseAddress(host) {
                    targetAddr = AppleTalkAddress(
                        network: parsed.network,
                        node: parsed.node,
                        socket: parsed.socket != 0 ? parsed.socket : ANAConstants.ddpSocket
                    )
                } else {
                    let found = try await ANAClient.discoverClients(
                        io: io, localAddress: boundLocal, replySocket: localSocket,
                        router: discovery.router, zones: discovery.zones,
                        targetZone: transport.zone == "*" ? nil : transport.zone,
                        interface: displayIface, timeout: timeoutDur
                    )
                    guard let match = found.first(where: { AppleTalkNameCodec.equalsCaseInsensitive($0.name, host) }),
                          let at = match.appleTalkAddress else {
                        throw ValidationError("Could not find 'MLS 2.0' client '\(host)' on \(displayIface).")
                    }
                    targetAddr = at
                }
                let wire = try ANAWireCodec.encodeDatagram(
                    ANADatagram(handlerID: ANAOpcodes.statusPoll, payload: ANAWireCodec.encodeStatusPoll(priority: 3)),
                    maxPayloadSize: ANAConstants.maxDDPPayloadSize
                )
                try await io.sendDDP(destination: targetAddr, sourceSocket: localSocket, protocolType: ANAConstants.ddpProtocolType, payload: wire)
                let deadline = ContinuousClock.now.advanced(by: timeoutDur)
                var decoded: ANAWorkstationStatus?
                while ContinuousClock.now < deadline {
                    if let raw = try await io.readDDP(),
                       raw.protocolType == ANAConstants.ddpProtocolType,
                       let dgram = try? ANAWireCodec.decodeDatagram(raw.payload),
                       dgram.handlerID == ANAOpcodes.statusReply {
                        decoded = try ANAWireCodec.decodeWorkstationStatus(dgram.payload)
                        break
                    }
                }
                guard let finalStatus = decoded else {
                    throw ANAClientError.timeout("0x01 workstation status")
                }
                status = finalStatus
            }

            printLine("Computer:       \(status.computerName)")
            printLine("Zone / Info:    \(status.zoneName)")
            printLine("OS Version:     \(status.formattedOSVersion)")
            printLine("Client Version: \(status.formattedClientVersion)")
            printLine("Activity:       \(status.activity)")
            printLine("Frontmost App:  \(status.frontmostApplication)")
            if !status.currentUser.isEmpty { printLine("Current User:   \(status.currentUser)") }
            if !status.formattedMACAddress.isEmpty { printLine("Ethernet MAC:   \(status.formattedMACAddress)") }
            printLine("Idle Time:      \(status.idleTicks / 60)s")
        }
    }

    // MARK: - aft ana privileges <host> / rename <host> <newName>

    struct Privileges: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "privileges",
            abstract: "Inspect administrator access privileges on an ANA/ARD workstation"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Workstation NBP name, AppleTalk address (net.node[.39]), or IPv4 host")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let privs = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.getPrivileges() }

            printLine("Privileges raw:          0x\(String(format: "%04x", privs.rawValue))")
            printLine("Enabled:                 \(privs.contains(.enabled))")
            printLine("Observe/Control/Lock:    \(privs.contains(.observeControlLock))")
            printLine("Send Messages:           \(privs.contains(.sendMessages))")
            printLine("Power Control:           \(privs.contains(.powerControl))")
            printLine("Open/Quit/Logout:        \(privs.contains(.openQuitLogout))")
            printLine("Copy/Install:            \(privs.contains(.copyInstall))")
            printLine("Delete Items:            \(privs.contains(.deleteItems))")
            printLine("Generate Reports:        \(privs.contains(.generateReports))")
            printLine("Change Settings:         \(privs.contains(.changeSettings))")
        }
    }

    struct Rename: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rename",
            abstract: "Rename a remote ANA/ARD workstation"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Workstation NBP name, AppleTalk address (net.node[.39]), or IPv4 host")
        var host: String

        @Argument(help: "New computer name")
        var newName: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.renameComputer(newName) }
            printLine("Renamed \(host) to '\(newName)': \(status)")
        }
    }

    // MARK: - aft ana info <host>

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "info",
            abstract: "Fetch hardware and software inventory report from an ANA/ARD workstation"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Workstation NBP name, AppleTalk address (net.node[.39]), or IPv4 host")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let (report, tier) = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { session in
                let inv = try await session.fetchInventory()
                return (inv, session.authTier)
            }

            printLine("Computer:       \(report.computerName)")
            printLine("Auth Tier:      \(tier)")
            if !report.cpuDescription.isEmpty { printLine("Processor:      \(report.cpuDescription)") }
            if report.ramMegabytes > 0 { printLine("Memory:         \(report.ramMegabytes) MB") }
            printLine("System:         \(report.osVersion)")
            printLine("Agent:          \(report.networkAssistantVersion)")
            if !report.appleTalkAddress.isEmpty { printLine("AppleTalk:      \(report.appleTalkAddress)") }
            if !report.ipAddress.isEmpty { printLine("IP Address:     \(report.ipAddress)") }
            if !report.macAddress.isEmpty { printLine("Ethernet MAC:   \(report.macAddress)") }
            if report.screenWidth > 0 { printLine("Display:        \(report.screenWidth)x\(report.screenHeight) (\(report.colorDepthBits)-bit)") }
            printLine("Screen Lock:    \(report.isScreenLocked ? "Locked" : "Unlocked")")
            if !report.frontmostApplication.isEmpty { printLine("Frontmost App:  \(report.frontmostApplication)") }
            if !report.mountedVolumes.isEmpty {
                printLine("Volumes:        \(report.mountedVolumes.joined(separator: ", "))")
            }
        }
    }

    // MARK: - aft ana message / lock / unlock / launch / empty-trash / logout / power / wol / ping

    struct Message: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "message", abstract: "Display an administrator text message (0x1E)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String
        @Argument var text: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.sendMessage(text, from: auth.adminName) }
            printLine("Sent message to \(host): \(status)")
        }
    }

    struct Lock: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "lock", abstract: "Engage the Screen Curtain (0x1F)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Option(name: .long, help: "Curtain message") var message: String = "Screen locked by Administrator."
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.setScreenLocked(true, message: message) }
            printLine("Locked \(host): \(status)")
        }
    }

    struct Unlock: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "unlock", abstract: "Release the Screen Curtain (0x1F)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.setScreenLocked(false, message: "") }
            printLine("Unlocked \(host): \(status)")
        }
    }

    struct Launch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "launch", abstract: "Open an application by its name (0x42)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String
        @Argument var application: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.openApplication(application) }
            printLine("Open '\(application)' on \(host): \(status)")
        }
    }

    struct EmptyTrash: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "empty-trash", abstract: "Empty the Trash on the remote workstation (0x26)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.emptyTrash() }
            printLine("Emptied Trash on \(host): \(status)")
        }
    }

    struct Logout: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "logout", abstract: "Log out the current user on the remote workstation (0x41)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.logoutUser() }
            printLine("Logged out user on \(host): \(status)")
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "restart", abstract: "Remotely restart workstation (0x3D)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Flag(name: .long, help: "Force restart immediately (action 3)") var force: Bool = false
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.restart(force: force) }
            printLine("Restarted \(host): \(status)")
        }
    }

    struct Shutdown: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "shutdown", abstract: "Remotely shut down workstation (0x3D)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Flag(name: .long, help: "Force shut down immediately (action 4)") var force: Bool = false
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.shutDown(force: force) }
            printLine("Shut down \(host): \(status)")
        }
    }

    struct Sleep: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "sleep", abstract: "Put workstation to sleep (0x3D action 6)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.sleep() }
            printLine("Sleep sent to \(host): \(status)")
        }
    }

    struct Wake: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "wake", abstract: "Wake workstation (0x3D action 5)")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let status = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.wake() }
            printLine("Wake sent to \(host): \(status)")
        }
    }

    struct WakeOnLAN: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "wol", abstract: "Send 0x1388 Wake-on-LAN magic packet over UDP 3283")
        @OptionGroup var parent: ANACommand
        @Option(name: .long, help: "Broadcast/target IPv4 address (default: 255.255.255.255)") var broadcast: String = "255.255.255.255"
        @Option(name: .long, help: "UDP port (default: 3283)") var port: UInt16 = ANAConstants.udpPort
        @Argument(help: "Target Ethernet MAC address (e.g. 00:0A:95:11:22:33)") var macAddress: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let parts = macAddress.split(whereSeparator: { $0 == ":" || $0 == "-" })
            let bytes = parts.compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6 else {
                throw ValidationError("Invalid MAC address '\(macAddress)'. Expected 6 hex octets like 00:0A:95:11:22:33.")
            }
            try await ANAClient.sendWakeOnLAN(macAddress: bytes, broadcastHost: broadcast, port: port)
            printLine("Sent NetCommander 0x1388 Wake-on-LAN magic packet for \(macAddress) to \(broadcast):\(port).")
        }
    }

    struct Ping: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ping", abstract: "Ping workstation via 0x2D->0x2E echo")
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let rtt = try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { try await $0.ping() }
            let ms = Double(rtt.components.seconds) * 1000.0 + Double(rtt.components.attoseconds) / 1e15
            print(String(format: "Ping reply from %@: %.2f ms", host, ms))
        }
    }

    /// Observe or control a remote Classic Mac / OS X screen via authentic NetCommander
    /// `0x23` negotiation, `0x03` tile/rect/CLUT framebuffer stream, `0x05` ARQ, and `0x20` input.
    struct Observe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "observe",
            abstract: "Observe/control remote screen (0x23/0x03/0x05/0x20) and save decoded framebuffer PNG"
        )
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Option(name: .long, help: "Output PNG file path for the decoded remote framebuffer")
        var out: String = "/tmp/ana-screen.png"

        @Option(name: .long, help: "Observation capture duration in seconds, longer if the first picture is not complete by then (default: 4.0)")
        var duration: Double = 4.0

        @Flag(name: .long, help: "Negotiate interactive shared control mode (mode=1) instead of read-only observe (mode=0)")
        var control: Bool = false

        @Flag(name: .long, help: "Use Classic legacy rect/scanline stream (useTileProtocol=false) instead of 32x32 tiles")
        var legacy: Bool = false

        @Option(name: .long, help: "Optional mouse click coordinate 'x,y' sent over opcode 0x20 during control mode")
        var click: String?

        @Argument var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let clickPoint: (UInt16, UInt16)?
            if let rawClick = click {
                let parts = rawClick.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, let x = UInt16(parts[0]), let y = UInt16(parts[1]) else {
                    throw ValidationError("Invalid --click '\(rawClick)'. Expected 'x,y' (e.g. '400,300').")
                }
                clickPoint = (x, y)
            } else {
                clickPoint = nil
            }

            let wantControl = control || clickPoint != nil
            let captureSecs = max(0.5, duration)
            let outputPath = out

            try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { session in
                let info = try await session.queryScreenInfo()
                printLine("Screen info: \(info.bounds.width)x\(info.bounds.height) @ \(info.colorDepth)-bit (busy=\(info.isBusy))")

                let stream = try await session.startObserving(
                    controlMode: wantControl ? .controlShared : .observe,
                    useTileProtocol: legacy ? false : nil
                )
                let modeDesc = legacy ? "legacy" : "auto"
                printLine("Started \(wantControl ? "control" : "observe") stream (mode=\(modeDesc))...")

                // Optionally inject 0x20 mouse click in control mode, then stop cleanly after duration.
                let helperTask = Task {
                    if let (cx, cy) = clickPoint {
                        try? await Task.sleep(for: .milliseconds(1500))
                        try? await session.sendMouseEvent(ANAMouseEvent(x: cx, y: cy, action: .move))
                        try? await Task.sleep(for: .milliseconds(100))
                        try? await session.sendMouseEvent(ANAMouseEvent(x: cx, y: cy, action: .buttonDown))
                        try? await Task.sleep(for: .milliseconds(100))
                        try? await session.sendMouseEvent(ANAMouseEvent(x: cx, y: cy, action: .buttonUp))
                    }
                    try? await Task.sleep(for: .seconds(captureSecs))
                    // A classic Mac sends 640x480 at 32 bits as 2,400 packets, which can take longer than the
                    // duration. Stopping early would save a picture with holes.
                    try? await session.waitUntilControllable()
                    try? await session.stopObserving()
                }
                defer { helperTask.cancel() }

                var frameCount = 0
                var totalTiles = 0
                var latestFB: ANAFramebuffer?
                for await frame in stream {
                    frameCount += 1
                    totalTiles += frame.appliedTileCount
                    latestFB = frame.framebuffer
                }

                guard let fb = latestFB else {
                    throw ANAClientError.timeout("No screen update packets (0x03) received within \(captureSecs)s")
                }
                guard let png = fb.toPNG() else {
                    throw ValidationError("Failed to encode \(fb.width)x\(fb.height) framebuffer as PNG")
                }
                try png.write(to: URL(fileURLWithPath: outputPath))
                printLine("Saved decoded framebuffer: \(outputPath) (\(fb.width)x\(fb.height), \(png.count) B, frames=\(frameCount), tiles=\(totalTiles), bitDepth=\(fb.bitDepth), cursor=(\(fb.cursorPosition.h),\(fb.cursorPosition.v)))")
            }
        }
    }

    /// Send remote mouse or keyboard input over ANA/ARD control mode (opcode `0x20`).
    struct Input: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "input",
            abstract: "Send remote mouse or keyboard input over ANA/ARD control mode (opcode 0x20)"
        )
        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions
        @Argument(help: "Workstation IPv4 host, AppleTalk address, or NBP 'MLS 2.0' name") var host: String
        @Option(name: .long, help: "Action: move, click, double-click, drag, key, or type") var action: String
        @Option(name: .long, help: "QuickDraw X coordinate") var x: Int?
        @Option(name: .long, help: "QuickDraw Y coordinate") var y: Int?
        @Option(name: .long, help: "Destination X coordinate for drag") var toX: Int?
        @Option(name: .long, help: "Destination Y coordinate for drag") var toY: Int?
        @Option(name: .long, help: "Key name (return, tab, escape, delete, up/down/left/right, f1-f12) or single character") var key: String?
        @Option(name: .long, help: "ASCII text string to type for --action type") var text: String?
        @Option(name: .long, help: "Comma-separated Classic Mac modifiers (command,shift,option,control)") var modifiers: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let modNames = modifiers?.split(separator: ",").map(String.init) ?? []
            let modFlags = try ANAAdbKeyMapper.parseModifiers(modNames)
            let norm = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")

            try await ANACommand.withConnectedSession(
                host: host, transport: transport, auth: auth, globalOptions: parent.root.globalOptions
            ) { session in
                _ = try await session.startObserving(controlMode: .controlShared, useTileProtocol: nil)
                try await session.waitUntilControllable()
                switch norm {
                case "move":
                    guard let x, let y else { throw ValidationError("--x and --y are required for move") }
                    try await session.sendMove(x: UInt16(clamping: x), y: UInt16(clamping: y), modifiers: modFlags)
                case "click":
                    guard let x, let y else { throw ValidationError("--x and --y are required for click") }
                    try await session.sendClick(x: UInt16(clamping: x), y: UInt16(clamping: y), modifiers: modFlags)
                case "double_click":
                    guard let x, let y else { throw ValidationError("--x and --y are required for double-click") }
                    try await session.sendDoubleClick(x: UInt16(clamping: x), y: UInt16(clamping: y), modifiers: modFlags)
                case "drag":
                    guard let x, let y, let toX, let toY else { throw ValidationError("--x, --y, --to-x, --to-y are required for drag") }
                    try await session.sendDrag(
                        fromX: UInt16(clamping: x), fromY: UInt16(clamping: y),
                        toX: UInt16(clamping: toX), toY: UInt16(clamping: toY),
                        modifiers: modFlags
                    )
                case "key":
                    guard let key, !key.isEmpty else { throw ValidationError("--key is required for key") }
                    _ = try await session.sendKeyCombo(key: key, modifiers: modFlags)
                case "type":
                    guard let text, !text.isEmpty else { throw ValidationError("--text is required for type") }
                    _ = try await session.typeText(text)
                default:
                    throw ValidationError("Unsupported --action '\(action)'. Expected move, click, double-click, drag, key, or type.")
                }
                try? await session.stopObserving()
            }
            printLine("Sent ANA input '\(action)' to \(host).")
        }
    }

    // MARK: - aft ana chat <host>

    /// Open a real-time two-way ANA 4.0 / ARD 1.0–1.2 Text Chat session (`0x0035` / `0x0036`)
    /// with a Classic Mac OS 8.1–9.2.2 or Mac OS X workstation (`Text Chat With Administrator`).
    struct Chat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "chat",
            abstract: "Start a real-time two-way Text Chat session (0x0035/0x0036) with an ANA/ARD workstation"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Workstation NBP 'MLS 2.0' name, AppleTalk address (net.node[.39]), or IPv4 host")
        var host: String

        @Option(name: .long, help: "Send an initial message immediately upon opening Text Chat")
        var message: String?

        @Option(name: .long, help: "Non-interactive wait timeout in seconds for a remote reply before closing")
        var waitReply: Double?

        @Option(name: .long, help: "Keep the chat open for this many seconds (sending keepalives) before closing cleanly")
        var duration: Double?

        @Flag(name: .long, help: "Print live typing updates as the workstation user types before pressing Next Line")
        var showTyping: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let adminComputer = auth.adminName
            let initialMessage = message
            let waitReplySecs = waitReply
            let holdDurationSecs = duration
            let printTyping = showTyping
            let targetHost = host

            try await ANACommand.withConnectedSession(
                host: targetHost,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                let chat = try await session.startTextChat(
                    adminName: adminComputer,
                    adminUserName: auth.user
                )
                printLine("Text Chat opened with \(chat.workstationName) as '\(adminComputer)'.")

                if let initial = initialMessage, !initial.isEmpty {
                    let sent = try await chat.sendMessage(initial)
                    for msg in sent {
                        printLine("[\(adminComputer)] \(msg.text)")
                    }
                }

                // Scripted / non-interactive mode when `--wait-reply` or `--duration` is supplied.
                if waitReplySecs != nil || holdDurationSecs != nil {
                    let maxSeconds = max(waitReplySecs ?? 0, holdDurationSecs ?? 0)
                    let stopOnFirstReply = (waitReplySecs != nil && holdDurationSecs == nil)
                    let deadlineTask = Task {
                        try? await Task.sleep(for: .milliseconds(max(100, Int(maxSeconds * 1000))))
                        await chat.close()
                    }
                    defer { deadlineTask.cancel() }

                    var lastTyping = ""
                    for await event in chat.events {
                        switch event {
                        case .opened:
                            break
                        case .peerTyping(let draft):
                            lastTyping = draft
                            if printTyping, !draft.isEmpty {
                                printLine("[\(chat.workstationName) typing] \(draft)")
                            }
                        case .message(let msg):
                            if msg.sender == .remote {
                                printLine("[\(chat.workstationName)] \(msg.text)")
                                if stopOnFirstReply {
                                    await chat.close()
                                }
                            }
                        case .keepaliveReceived:
                            break
                        case .closed(let reason):
                            if !lastTyping.isEmpty, printTyping {
                                lastTyping = ""
                            }
                            printLine("Text Chat closed (\(reason.rawValue)).")
                        }
                    }
                    return
                }

                // Interactive mode: stream incoming events while reading lines off the cooperative pool.
                print("Type a message and press Return to send. Type /quit or press Ctrl-D to end chat.")
                let wsName = chat.workstationName
                let eventTask = Task {
                    for await event in chat.events {
                        switch event {
                        case .opened:
                            break
                        case .peerTyping(let draft):
                            if printTyping, !draft.isEmpty {
                                printLine("[\(wsName) typing] \(draft)")
                            }
                        case .message(let msg):
                            if msg.sender == .remote {
                                printLine("[\(wsName)] \(msg.text)")
                            }
                        case .keepaliveReceived:
                            break
                        case .closed(let reason):
                            printLine("Text Chat closed (\(reason.rawValue)).")
                        }
                    }
                }

                while await chat.state == .active {
                    guard let rawLine = await TerminalHelpers.readLineAsync(strippingNewline: true) else {
                        break
                    }
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed == "/quit" || trimmed == "/exit" {
                        break
                    }
                    guard !rawLine.isEmpty else { continue }
                    if await chat.state != .active { break }
                    do {
                        _ = try await chat.sendMessage(rawLine)
                    } catch {
                        printLine("Failed to send message: \(error)")
                        break
                    }
                }

                await chat.close()
                await eventTask.value
            }
        }
    }
}
