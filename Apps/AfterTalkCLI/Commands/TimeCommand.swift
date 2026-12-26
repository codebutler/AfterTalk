// TimeCommand.swift
// AfterTalkCLI
//
// Network Time Server CLI (`aft time serve` & `aft time query`):
// - TimeLord over AppleTalk ATP (`<name>:TimeLord@<zone>`) for System 6–8.1 / Apple IIgs
// - Local RFC 4330 SNTP/NTP responder (UDP port 123, configurable) for Mac OS 8.5–9

import ArgumentParser
import Foundation
import AppleTalkCore
import AFPProtocol
import TimeServer
import Shared
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct TimeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "time",
        abstract: "Network time server for Classic Macs (TimeLord ATP + local SNTP/NTP)",
        subcommands: [Serve.self, Query.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - aft time serve

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start TimeLord (AppleTalk ATP) and/or local SNTP/NTP (UDP) time server"
        )

        @OptionGroup var parent: TimeCommand

        @Flag(inversion: .prefixedNo, help: "Enable TimeLord over AppleTalk ATP (default: enabled)")
        var timelord: Bool = true

        @Flag(inversion: .prefixedNo, help: "Enable local SNTP/NTP UDP responder (default: enabled)")
        var sntp: Bool = true

        @Option(name: .long, help: "UDP port for SNTP/NTP server (default: 123)")
        var sntpPort: UInt16 = SNTPConstants.defaultPort

        @Option(name: .long, help: "Bind address for SNTP/NTP server (default: 0.0.0.0)")
        var sntpHost: String = "0.0.0.0"

        @Flag(name: .long, help: "Serve GMT / UTC timestamps in TimeLord (opt-in; matches historical Netatalk 1.5 default)")
        var gmt: Bool = false

        @Flag(name: .long, help: "Serve host local wall-clock timestamps in TimeLord (default; matches Timelord 1.4 & Netatalk timelord -l)")
        var local: Bool = false

        @Option(name: [.short, .long], help: "TimeLord NBP server name (default: host name)")
        var name: String?

        @Option(name: .long, help: "AppleTalk zone for TimeLord NBP registration (default: '*')")
        var zone: String = "*"

        @Option(name: [.short, .long], help: "Interface name (e.g. en0, vmenet0), 'ltoudp', 'ltoudp://group:port', or 'aurp://host:port'")
        var interface: String?

        @Option(name: .long, help: "Transport: ethertalk, ltoudp, or aurp")
        var transport: String?

        @Option(name: .long, help: "Static DDP socket for TimeLord (default: 204)")
        var socket: UInt8?

        func validate() throws {
            if !timelord && !sntp {
                throw ValidationError("Enable at least one service (--timelord and/or --sntp).")
            }
            if gmt && local {
                throw ValidationError("Cannot specify both --gmt and --local.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            // Default to `.local` matching Timelord 1.4 (`DRVR 45 @ 0x04b0`) and tardis 1.6
            // (`NETW 128 @ 0x02aa`, raw `_SetDateTime` without PRAM GMT offset).
            let tzMode: TimeLordTimeZoneMode = gmt ? .gmt : .local
            let serverName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = (serverName?.isEmpty == false)
                ? serverName!
                : TimeLordServerConfiguration.defaultServerName()

            var activeTimeLord: TimeLordServer?
            var activeTimeLordIO: AppleTalkDatagramIO?
            var activeSNTP: SNTPServer?

            do {
                if timelord {
                    let (io, effectiveInterface, openSpec) = try makeAppleTalkIO(socket: socket)
                    try await io.open(interface: openSpec, promiscuous: true)
                    activeTimeLordIO = io

                    let tlConfig = TimeLordServerConfiguration(
                        serverName: effectiveName,
                        zone: zone,
                        timeZoneMode: tzMode,
                        socket: socket
                    )
                    let server = TimeLordServer(
                        io: io,
                        interface: effectiveInterface,
                        ownsIO: false,
                        configuration: tlConfig,
                        onEvent: { event in
                            switch event {
                            case .timeServed(let rec):
                                let who = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                                let ctx = rec.context.map { " [\($0.rawValue)]" } ?? ""
                                print("[timelord] Served time to \(who)\(ctx) -> macTime=\(rec.servedMacTime)")
                                fflush(nil)
                            case .invalidRequest(let cmd, let client):
                                print("[timelord] Rejected invalid command \(cmd) from \(client.network).\(client.node).\(client.socket)")
                                fflush(nil)
                            case .started, .stopped:
                                break
                            }
                        }
                    )
                    let bound = try await server.start()
                    activeTimeLord = server
                    print("TimeLord (AppleTalk ATP) started")
                    print("  NBP Entity: \(NBPNameMatcher.fitted(effectiveName)):\(TimeLordConstants.nbpType)@\(zone)")
                    print("  AppleTalk:  \(bound.network).\(bound.node).\(bound.socket) on \(effectiveInterface)")
                    print("  Time Zone:  \(tzMode.displayName)")
                    fflush(nil)
                }

                if sntp {
                    let sntpConfig = SNTPServerConfiguration(host: sntpHost, port: sntpPort)
                    let server = SNTPServer(
                        configuration: sntpConfig,
                        onEvent: { event in
                            switch event {
                            case .timeServed(let rec):
                                print("[sntp]     Served NTPv\(rec.ntpVersion) reply to \(rec.clientAddress)")
                                fflush(nil)
                            case .invalidPacket(let from, let reason):
                                print("[sntp]     Ignored packet from \(from): \(reason)")
                                fflush(nil)
                            case .started, .stopped:
                                break
                            }
                        }
                    )
                    do {
                        let boundPort = try await server.start()
                        activeSNTP = server
                        print("SNTP / NTP (UDP) started")
                        print("  Listening:  udp://\(sntpHost):\(boundPort)")
                        print("  Stratum:    \(sntpConfig.stratum) (LOCL)")
                        fflush(nil)
                    } catch {
                        if activeTimeLord != nil {
                            // Keep TimeLord running when UDP 123 requires privileges or is already bound.
                            let warning = "Warning: SNTP server could not start: \(error.localizedDescription)\n"
                                + "         Continuing with TimeLord over AppleTalk only.\n"
                            FileHandle.standardError.write(Data(warning.utf8))
                        } else {
                            throw error
                        }
                    }
                }

                print("Press Ctrl+C to stop.")
                fflush(nil)

                await waitForShutdownSignal()
                print("\nShutting down Network Time Server...")
                fflush(nil)
                await activeSNTP?.stop()
                await activeTimeLord?.stop()
                await activeTimeLordIO?.close()
            } catch {
                await activeSNTP?.stop()
                await activeTimeLord?.stop()
                await activeTimeLordIO?.close()
                throw error
            }
        }

        private func makeAppleTalkIO(socket: UInt8?) throws -> (AppleTalkDatagramIO, String, String) {
            let rawInterface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowerIface = rawInterface.lowercased()
            let lowerTransport = transport?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

            if lowerTransport == "tashtalk" || TashTalkConstants.isTashTalkInterface(rawInterface) {
                let rawDev = rawInterface.isEmpty
                    ? (SerialPortDiscovery.availableDevices().first?.path ?? "")
                    : rawInterface
                let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev
                guard !devPath.isEmpty else {
                    throw ValidationError("Specify a TashTalk serial device via --interface /dev/cu.usbserial-... (or tashtalk:///dev/...).")
                }
                let spec = TashTalkConstants.interfaceString(device: devPath)
                return (TashTalkService(devicePath: devPath, isServerNode: true), spec, spec)
            }

            if lowerTransport == "ltoudp" || lowerIface == "ltoudp" || lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
                let parsed = (lowerIface.hasPrefix(LToUDPConstants.interfacePrefix))
                    ? LToUDPConstants.parseSpec(rawInterface)
                    : nil
                let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
                let port = parsed?.port ?? LToUDPConstants.defaultPort
                let spec = LToUDPConstants.interfaceString(group: group, port: port)
                return (LToUDPService(group: group, port: port, isServerNode: true), spec, spec)
            }

            if lowerTransport == "aurp" || lowerIface.hasPrefix(AURPConstants.interfacePrefix) {
                guard let parsed = AURPConstants.parseSpec(rawInterface) else {
                    throw ValidationError("Invalid AURP peer specification '\(rawInterface)'. Expected aurp://host[:port].")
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

            let effectiveInterface = rawInterface.isEmpty
                ? NetworkInterfaces.defaultEthernetInterface()
                : rawInterface
            let io: AppleTalkDatagramIO
            #if os(macOS)
            if parent.root.globalOptions.mode == .xpc {
                io = XPCDDPDatagramIO(socket: socket ?? TimeLordConstants.defaultStandaloneSocket)
            } else {
                io = LocalAppleTalkService()
            }
            #else
            io = LocalAppleTalkService()
            #endif

            let openSpec = parent.root.globalOptions.receiveInterface.map { "\(effectiveInterface),\($0)" }
                ?? effectiveInterface
            return (io, effectiveInterface, openSpec)
        }
    }

    // MARK: - aft time query

    struct Query: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "query",
            abstract: "Query a TimeLord (AppleTalk) or SNTP/NTP (UDP) time server"
        )

        @OptionGroup var parent: TimeCommand

        @Option(name: .long, help: "SNTP/NTP server host or IP (queries UDP SNTP instead of TimeLord)")
        var sntp: String?

        @Option(name: .long, help: "SNTP/NTP UDP port (default: 123)")
        var port: UInt16 = SNTPConstants.defaultPort

        @Option(name: .long, help: "NTP version to send in SNTP query: 3 or 4 (default: 4)")
        var ntpVersion: UInt8 = 4

        @Option(name: [.short, .long], help: "AppleTalk interface (e.g. en0, vmenet0, ltoudp) for TimeLord query")
        var interface: String?

        @Option(name: .long, help: "TimeLord server AppleTalk address (net.node.socket) or NBP name (default: '=')")
        var server: String = "="

        @Option(name: .long, help: "AppleTalk zone for TimeLord discovery (default: '*')")
        var zone: String = "*"

        @Flag(name: .long, help: "Interpret TimeLord timestamp as local time instead of GMT")
        var local: Bool = false

        @Option(name: .long, help: "Query timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

            if let host = sntp, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let result = try await SNTPClient.query(
                    host: host,
                    port: port,
                    version: ntpVersion,
                    timeout: .milliseconds(max(200, Int(timeout * 1000)))
                )
                print("SNTP Server: \(host):\(port)")
                print("  Version:   NTPv\(result.reply.version) (stratum \(result.reply.stratum))")
                print("  Time UTC:  \(iso.string(from: result.serverDate))")
                print("  RTT:       \(String(format: "%.2f", result.roundTripSeconds * 1000)) ms")
                return
            }

            let rawInterface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowerIface = rawInterface.lowercased()
            let io: AppleTalkDatagramIO
            let spec: String

            if TashTalkConstants.isTashTalkInterface(rawInterface),
               let devPath = TashTalkConstants.parseSpec(rawInterface) {
                spec = TashTalkConstants.interfaceString(device: devPath)
                io = TashTalkService(devicePath: devPath)
            } else if lowerIface == "ltoudp" || lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
                let parsed = lowerIface == "ltoudp" ? nil : LToUDPConstants.parseSpec(rawInterface)
                let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
                let p = parsed?.port ?? LToUDPConstants.defaultPort
                spec = LToUDPConstants.interfaceString(group: group, port: p)
                io = LToUDPService(group: group, port: p)
            } else {
                spec = rawInterface.isEmpty ? NetworkInterfaces.defaultEthernetInterface() : rawInterface
                io = LocalAppleTalkService()
            }

            let replySocket: UInt8 = 0x26
            try await io.open(interface: spec, promiscuous: true)
            do {
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: spec,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                let targetAddr: AppleTalkAddress
                let targetLabel: String
                if let parsed = try? AddressParser.parseAddress(server), parsed.socket != 0 {
                    targetAddr = parsed
                    targetLabel = "\(parsed.network).\(parsed.node).\(parsed.socket)"
                } else {
                    let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                        io: io,
                        localAddress: localAddr,
                        replySocket: replySocket,
                        router: discovery.router,
                        object: server,
                        type: TimeLordConstants.nbpType,
                        zone: zone,
                        timeout: .milliseconds(max(500, Int(timeout * 1000))),
                        retryInterval: .seconds(1)
                    )
                    guard let first = tuples.first else {
                        await io.close()
                        throw ValidationError("No TimeLord server matching '\(server):\(TimeLordConstants.nbpType)@\(zone)' found on \(spec).")
                    }
                    targetAddr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
                    targetLabel = "\(first.object):\(first.type)@\(first.zone) (\(first.network).\(first.node).\(first.socket))"
                }

                let result = try await TimeLordClient.query(
                    io: io,
                    localSocket: replySocket,
                    serverAddress: targetAddr,
                    timeout: .milliseconds(max(200, Int(timeout * 1000)))
                )
                await io.close()

                let mode: TimeLordTimeZoneMode = local ? .local : .gmt
                let date = result.date(mode: mode)
                print("TimeLord Server: \(targetLabel)")
                print("  Mac Epoch:     \(result.macTimestamp) (\(mode.displayName))")
                print("  Time:          \(iso.string(from: date))")
                print("  RTT:           \(String(format: "%.2f", result.roundTripSeconds * 1000)) ms")
            } catch {
                await io.close()
                throw error
            }
        }
    }
}

private func waitForShutdownSignal() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let state = TimeShutdownResumeOnce(continuation: continuation, sources: [sigIntSource, sigTermSource])
        sigIntSource.setEventHandler { state.resume() }
        sigTermSource.setEventHandler { state.resume() }
        sigIntSource.resume()
        sigTermSource.resume()
    }
}

private final class TimeShutdownResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var sources: [DispatchSourceSignal]

    init(continuation: CheckedContinuation<Void, Never>, sources: [DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [DispatchSourceSignal]
        lock.lock()
        cont = continuation
        continuation = nil
        srcs = sources
        sources = []
        lock.unlock()

        for src in srcs { src.cancel() }
        cont?.resume()
    }
}
