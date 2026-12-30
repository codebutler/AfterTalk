// AFPMountCommand.swift
// AfterTalkCLI
//
// Mounts a Classic Mac AFP volume onto a local directory using pure-Swift Linux FUSE 3.

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import AFPSession
import AFPFuse
import Shared
import Utilities
import AppleTalkCore

#if os(Linux)
import Glibc
#endif

struct AFPMountCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mount",
        abstract: "Mount an AFP volume via FUSE (Linux)"
    )

    @OptionGroup var parent: AFPCommand

    @Argument(help: "Local directory where the AFP volume will be mounted")
    var mountPoint: String

    @Option(
        name: [.customShort("H"), .long],
        help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
    )
    var host: String

    @Option(name: .shortAndLong, help: "Port number (default: 548)")
    var port: UInt16 = 548

    @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host format)")
    var transport: String?

    @Flag(name: .long, help: "Shortcut for --transport ltoudp (LocalTalk over UDP 239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
    var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

    @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
    var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path (implies --transport tashtalk)")
    var serialDevice: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (implies --transport aurp, default port 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
    var interface: String?

    @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/ltoudp (default: auto)")
    var localNode: UInt8?

    @Option(name: .shortAndLong, help: "Username for authentication")
    var user: String?

    @Option(name: [.customShort("P"), .long], help: "Password (prefer --password-stdin or AFTERTALK_PASSWORD env var)")
    var pass: String?

    @Flag(name: .long, help: "Read password from stdin")
    var passwordStdin: Bool = false

    @Flag(name: .shortAndLong, help: "Connect as guest")
    var guest: Bool = false

    @Option(name: .shortAndLong, help: "Volume name to mount (auto-selected if server has only one)")
    var volume: String?

    @Option(name: .long, help: "Volume password (if the volume requires one). Visible in the process list, prefer AFTERTALK_VOLUME_PASSWORD")
    var volumePassword: String?

    @Flag(name: .long, help: "Send the login password unencrypted if the server accepts nothing else. Anyone on the network could read it")
    var allowCleartextPassword: Bool = false

    @Flag(name: .long, help: "Mount volume read-only")
    var readOnly: Bool = false

    @Flag(name: .long, help: "Allow other local users to access the mount (requires user_allow_other in /etc/fuse.conf)")
    var allowOther: Bool = false

    func validate() throws {
        if let t = transport?.lowercased(), t != "tcp" && t != "ethertalk" && t != "ltoudp" && t != "tashtalk" && t != "aurp" {
            throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', 'ltoudp', 'tashtalk', or 'aurp'.")
        }
        if transport?.lowercased() == "ethertalk" && interface == nil {
            throw ValidationError("--interface is required when using --transport ethertalk.")
        }
        if transport?.lowercased() == "aurp" && aurp == nil {
            throw ValidationError("--aurp <peer-host[:387]> is required when using --transport aurp.")
        }
    }

    func run() async throws {
        #if !os(Linux)
        print("FUSE mounting (`aft afp mount`) is supported on Linux.")
        print("On macOS, mount natively via FSKit:")
        print("  mount -F -t aft \"aft://\(user ?? "guest")@\(host):\(port)/\(volume ?? "")\" \(mountPoint)")
        throw ExitCode(1)
        #else
        parent.root.globalOptions.configureLogging()

        let fuseEnv = FuseMountSession.probeEnvironment()
        guard fuseEnv.fusermountPath != nil else {
            throw FuseMountError.fusermountNotFound
        }
        guard fuseEnv.fuseDeviceExists else {
            throw FuseMountError.fuseDeviceUnavailable("/dev/fuse does not exist (load the fuse kernel module)")
        }
        guard fuseEnv.fuseDeviceAccessible else {
            throw FuseMountError.fuseDeviceUnavailable("/dev/fuse is not readable/writable (check fuse group permissions)")
        }

        let resolvedMountPoint = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedMountPoint, isDirectory: &isDir), isDir.boolValue else {
            throw FuseMountError.mountPointInvalid(resolvedMountPoint)
        }

        let transportMode: String
        if aurp != nil {
            transportMode = "aurp"
        } else if serialDevice != nil || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
            transportMode = "tashtalk"
        } else if ltoudp {
            transportMode = "ltoudp"
        } else if transport == nil && (interface.map { UDPEthernetSpec.isUDPEthernetInterface($0) } ?? false) {
            transportMode = "ethertalk"
        } else {
            transportMode = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
        }
        let factory = try parent.root.globalOptions.makeServiceFactory()

        let networkTransport: NetworkTransport
        let serverAddress: AppleTalkAddress?
        let node: UInt8?

        switch transportMode {
        case "ethertalk":
            let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
            let address = try AddressParser.parseAddress(host)
            networkTransport = .etherTalk(interface: interfaceName)
            serverAddress = address
            node = localNode ?? 1
        case "ltoudp":
            let address = try AddressParser.parseAddress(host)
            networkTransport = .ltoUDP(group: ltoudpGroup, port: ltoudpPort)
            serverAddress = address
            node = localNode
        case "tashtalk":
            let rawDev = serialDevice ?? interface ?? SerialPortDiscovery.availableDevices().first?.path ?? ""
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !devPath.isEmpty else {
                throw ValidationError("--serial-device <path> (or --interface /dev/ttyUSB0) is required for --transport tashtalk.")
            }
            let address = try AddressParser.parseAddress(host)
            networkTransport = .tashTalk(device: devPath)
            serverAddress = address
            node = localNode
        case "aurp":
            guard let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                throw ValidationError("Invalid --aurp peer specification.")
            }
            let address = try AddressParser.parseAddress(host)
            networkTransport = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort)
            serverAddress = address
            node = localNode ?? 1
        default:
            networkTransport = .tcp(host: host, port: port)
            serverAddress = nil
            node = nil
        }

        let afpTransport = factory.createTransport(
            transport: networkTransport,
            serverAddress: serverAddress,
            localNode: node
        )
        let client = AFPClient(transport: afpTransport)
        if readOnly {
            await client.setReadOnly(true)
        }

        print("Connecting to \(host)...")
        try await client.connect()

        let effectiveGuest = guest || user == nil
        var authUsername = ""
        var authPassword = ""

        do {
            if effectiveGuest {
                try await client.loginGuest()
            } else if let username = user {
                let password: String
                if passwordStdin {
                    guard let stdinPass = await TerminalHelpers.readPasswordFromStdinAsync() else {
                        throw ValidationError("Failed to read password from stdin")
                    }
                    password = stdinPass
                } else if let p = pass {
                    password = p
                } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                    password = envPass
                } else {
                    print("Password: ", terminator: "")
                    fflush(nil)
                    guard let prompted = await TerminalHelpers.readPasswordAsync() else {
                        await client.disconnect()
                        return
                    }
                    password = prompted
                }
                authUsername = username
                authPassword = password
                try await explainingCleartextRefusal(repeatWith: "--allow-cleartext-password") {
                    try await client.login(
                        username: username,
                        password: password,
                        allowCleartext: allowCleartextPassword
                    )
                }
            }

            let volumes = try await client.getVolumes()
            guard !volumes.isEmpty else {
                print("No volumes available on server.")
                await client.disconnect()
                throw ExitCode(1)
            }

            let selectedVolumeName: String
            if let requested = volume {
                guard volumes.contains(where: { $0.name == requested }) else {
                    print("Volume not found: \(requested)")
                    print("Available volumes: \(volumes.map { $0.name.sanitizedForDisplay() }.joined(separator: ", "))")
                    await client.disconnect()
                    throw ExitCode(1)
                }
                selectedVolumeName = requested
            } else if volumes.count == 1 {
                selectedVolumeName = volumes[0].name
            } else {
                print("Multiple volumes available. Specify one with --volume:")
                for v in volumes {
                    print("  \(v.name.sanitizedForDisplay())\(v.hasPassword ? " (password protected)" : "")")
                }
                await client.disconnect()
                throw ExitCode(1)
            }

            let needsVolumePassword = volumes.first { $0.name == selectedVolumeName }?.hasPassword ?? false
            let volumeLoginPassword = volumePassword ?? AFPVolumePasswordEnvironment.value(ifNeeded: needsVolumePassword)
            let volID = try await client.openVolume(name: selectedVolumeName, password: volumeLoginPassword)
            let reconnectCreds = AFPFuseReconnectCredentials(
                username: authUsername,
                password: authPassword,
                isGuest: effectiveGuest,
                volumePassword: volumeLoginPassword
            )
            let config = AFPFuseConfiguration(
                volumeID: volID,
                volumeName: selectedVolumeName,
                readOnly: readOnly,
                uid: UInt32(Glibc.getuid()),
                gid: UInt32(Glibc.getgid()),
                credentials: reconnectCreds
            )
            let fs = AFPFuseFileSystem(client: client, config: config)
            let sourceName = "aft://\(host)/\(selectedVolumeName)"
            let session = FuseMountSession(
                mountPoint: resolvedMountPoint,
                filesystem: fs,
                fsName: sourceName,
                allowOther: allowOther
            )

            // Install SIGINT/SIGTERM handlers to cleanly unmount
            let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            sigintSource.setEventHandler { session.stop() }
            sigtermSource.setEventHandler { session.stop() }
            sigintSource.resume()
            sigtermSource.resume()
            defer {
                sigintSource.cancel()
                sigtermSource.cancel()
            }

            print("Mounted \"\(selectedVolumeName)\" at \(resolvedMountPoint)\(readOnly ? " (read-only)" : "").")
            print("Press Ctrl+C or run `fusermount3 -u \(resolvedMountPoint)` to unmount.")

            try await CLIServerTelemetry.withHeartbeat {
                try await session.mountAndRun()
            }
            let activeVolID = await fs.activeVolumeID
            try? await client.closeVolume(activeVolID)
            await client.disconnect()
            print("Unmounted \(resolvedMountPoint).")
        } catch {
            await client.disconnect()
            throw error
        }
        #endif
    }
}
