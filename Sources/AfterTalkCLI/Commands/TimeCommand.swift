// TimeCommand.swift
// AfterTalkCLI
//
// Network Time Server CLI (`aft time serve` & `aft time query`):
// - TimeLord over AppleTalk ATP (`<name>:TimeLord@<zone>`) for System 6–8.1 / Apple IIgs
// - Local RFC 4330 SNTP/NTP responder (UDP port 123, configurable) for Mac OS 8.5–9

import ArgumentParser
import Foundation
import AFPSession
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
        var timelord: Bool = TimeServerServiceConfiguration.Defaults.enableTimeLord

        @Flag(inversion: .prefixedNo, help: "Enable local SNTP/NTP UDP responder (default: enabled)")
        var sntp: Bool = TimeServerServiceConfiguration.Defaults.enableSNTP

        @Option(name: .long, help: "UDP port for SNTP/NTP server (default: 123)")
        var sntpPort: UInt16 = TimeServerServiceConfiguration.Defaults.sntpPort

        @Option(name: .long, help: "Bind address for SNTP/NTP server (default: 0.0.0.0)")
        var sntpHost: String = TimeServerServiceConfiguration.Defaults.sntpHost

        @Flag(name: .long, help: "Serve GMT / UTC timestamps in TimeLord (opt-in; matches historical Netatalk 1.5 default)")
        var gmt: Bool = false

        @Flag(name: .long, help: "Serve host local wall-clock timestamps in TimeLord (default; matches Timelord 1.4 & Netatalk timelord -l)")
        var local: Bool = false

        @Option(name: [.short, .long], help: "TimeLord NBP server name (default: host name)")
        var name: String?

        @Option(name: .long, help: "AppleTalk zone for TimeLord NBP registration (default: '*')")
        var zone: String = TimeServerServiceConfiguration.Defaults.zone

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
            let tzMode: TimeLordTimeZoneMode = gmt ? .gmt : TimeServerServiceConfiguration.Defaults.timeZoneMode
            let serviceConfig: TimeServerServiceConfiguration
            do {
                serviceConfig = try TimeServerServiceConfiguration.build(
                    enableTimeLord: timelord,
                    enableSNTP: sntp,
                    serverName: name,
                    zone: zone,
                    timeZoneMode: tzMode,
                    socket: socket,
                    sntpHost: sntpHost,
                    sntpPort: sntpPort
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }

            var activeTimeLord: TimeLordServer?
            var activeTimeLordIO: (any AppleTalkDatagramIO)?
            var activeSNTP: SNTPServer?

            do {
                if serviceConfig.enableTimeLord {
                    let (io, effectiveInterface, openSpec) = try makeAppleTalkIO(socket: serviceConfig.resolvedTimeLordSocket)
                    try await io.open(interface: openSpec, promiscuous: true)
                    activeTimeLordIO = io

                    let tlConfig = serviceConfig.buildTimeLordConfiguration()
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
                    print("  NBP Entity: \(NBPNameMatcher.fitted(tlConfig.serverName)):\(TimeLordConstants.nbpType)@\(tlConfig.zone)")
                    print("  AppleTalk:  \(bound.network).\(bound.node).\(bound.socket) on \(effectiveInterface)")
                    print("  Time Zone:  \(tlConfig.timeZoneMode.displayName)")
                    fflush(nil)
                }

                if serviceConfig.enableSNTP {
                    let sntpConfig = serviceConfig.buildSNTPConfiguration()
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
                        print("  Listening:  udp://\(sntpConfig.host):\(boundPort)")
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

                await CLIServerTelemetry.withHeartbeat {
                    await waitForShutdownSignal()
                }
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

        private func makeAppleTalkIO(socket: UInt8) throws -> (any AppleTalkDatagramIO, String, String) {
            let rawInterface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolved: NetworkTransport
            do {
                resolved = try AppleTalkDatagramOpener.resolveTransport(
                    interface: rawInterface.isEmpty ? nil : rawInterface,
                    transport: transport?.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
            let built = try AppleTalkDatagramOpener.make(
                transport: resolved,
                mode: parent.root.globalOptions.mode,
                replySocket: socket,
                receiveInterface: parent.root.globalOptions.receiveInterface,
                isServerNode: true
            )
            return (built.io, built.interface, built.openSpec)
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

            let replySocket: UInt8 = 0x26
            let resolved = try AppleTalkDatagramOpener.resolveTransport(
                interface: interface?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let opened = try await AppleTalkDatagramOpener.open(
                transport: resolved,
                mode: parent.root.globalOptions.mode,
                replySocket: replySocket,
                receiveInterface: parent.root.globalOptions.receiveInterface,
                promiscuous: true
            )
            let io = opened.io
            let spec = opened.interface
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
    private var sources: [any DispatchSourceSignal]

    init(continuation: CheckedContinuation<Void, Never>, sources: [any DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [any DispatchSourceSignal]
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
