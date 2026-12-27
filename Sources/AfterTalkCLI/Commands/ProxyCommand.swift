// ProxyCommand.swift
// AfterTalkCLI
//
// CLI commands for the Retro HTTP Proxy & Retro TLS Bridge (mini stunnel):
// - `aft proxy serve` — run both HTTP proxy and TLS bridge forwards together
// - `aft proxy http`  — run the Retro HTTP Proxy standalone
// - `aft proxy tls`   — run the Retro TLS Bridge standalone

public import ArgumentParser
import Foundation
import RetroProxy
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension RetroTransformMode: ExpressibleByArgument {}

struct ProxyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "proxy",
        abstract: "Retro HTTP proxy and TLS downgrade bridge for Classic Mac internet apps",
        subcommands: [Serve.self, HTTP.self, TLS.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - Shared HTTP Proxy Options

    struct HTTPProxyOptions: ParsableArguments {
        @Option(name: [.customLong("host"), .customLong("bind")],
                help: "Local address to bind HTTP proxy (default: 0.0.0.0)")
        var host: String = RetroProxyDefaults.bindHost

        @Option(name: [.short, .long],
                help: "Local TCP port for HTTP proxy (default: 1984)")
        var port: UInt16 = RetroProxyDefaults.httpPort

        @Option(name: .long,
                help: "Transform mode: passthrough, retro, wayback (default: passthrough)")
        var transform: RetroTransformMode = RetroProxyDefaults.transformMode

        @Option(name: .long,
                help: "Wayback Machine date pin YYYYMMDD (used when --transform wayback)")
        var waybackDate: String = RetroProxyDefaults.waybackDate

        @Option(name: .long,
                help: "Wayback Machine base URL (default: https://web.archive.org)")
        var waybackBaseUrl: String?

        @Flag(name: .long,
              help: "Do not automatically upgrade http:// requests to https:// upstream")
        var noHttpsUpgrade: Bool = false

        @Flag(name: .long,
              help: "Disable WebP/AVIF/PNG to JPEG/GIF image transcoding in retro mode")
        var noImageTranscode: Bool = false

        @Option(name: .long,
                help: "Maximum image width in pixels when transcoding in retro mode (default: 640)")
        var maxImageWidth: Int = RetroProxyDefaults.maxImageWidth

        @Option(name: .long,
                help: "Maximum buffered upstream HTTP response body size in bytes (default: 33554432)")
        var maxBodyBytes: Int?

        @Option(name: .long,
                help: "Upstream TCP/TLS connection timeout in seconds (default: 20)")
        var connectTimeout: Int?

        @Flag(name: .long,
              help: "Disable upstream X.509 certificate verification (intended for local loopback testing only)")
        var allowInsecureTls: Bool = RetroProxyDefaults.allowInsecureUpstreamTLS

        func makeConfiguration() throws -> RetroHTTPProxyConfiguration {
            do {
                return try RetroHTTPProxyConfiguration.build(
                    bindHost: host,
                    port: port,
                    transformMode: transform,
                    upgradeHTTPToHTTPS: !noHttpsUpgrade,
                    waybackDate: waybackDate,
                    transcodeModernImages: !noImageTranscode,
                    maxImageWidth: maxImageWidth,
                    allowInsecureUpstreamTLS: allowInsecureTls,
                    maxBodyBytes: maxBodyBytes ?? RetroProxyDefaults.maxBodyBytes,
                    connectTimeoutSeconds: connectTimeout ?? RetroProxyDefaults.connectTimeoutSeconds,
                    waybackBaseURL: waybackBaseUrl
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }
    }

    // MARK: - Shared TLS Bridge Options

    struct TLSBridgeOptions: ParsableArguments {
        @Option(name: .long,
                help: "Local address to bind TLS bridge listeners (default: 0.0.0.0)")
        var tlsBindHost: String = RetroProxyDefaults.tlsBindHost

        @Option(name: [.short, .long],
                help: "Port forward rule localPort:remoteHost:remotePort[:none|smtp|imap|pop3] (repeatable)")
        var forward: [String] = []

        @Option(name: .long,
                help: "Built-in preset to enable: irc, imaps, pop3s, smtps, smtp-starttls, nntps (repeatable)")
        var preset: [String] = []

        func parseRules(allowInsecureTLS: Bool = false) throws -> [TLSBridgeForwardRule] {
            do {
                return try TLSBridgeRuleBuilder.build(
                    presets: preset,
                    forwardSpecs: forward,
                    localHost: tlsBindHost,
                    allowInsecureTLS: allowInsecureTLS
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }
    }

    // MARK: - `aft proxy serve`

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Run the Retro HTTP Proxy and optional TLS Bridge forwards together"
        )

        @OptionGroup var parent: ProxyCommand
        @OptionGroup var httpOptions: HTTPProxyOptions
        @OptionGroup var tlsOptions: TLSBridgeOptions

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let httpConfig = try httpOptions.makeConfiguration()
            let tlsRules = try tlsOptions.parseRules(allowInsecureTLS: httpOptions.allowInsecureTls)

            let logBuffer = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity) { entry in
                ProxyCommand.printLogEntry(entry)
            }

            let httpServer = RetroHTTPProxyServer(configuration: httpConfig, logBuffer: logBuffer)
            let tlsBridge = RetroTLSBridgeServer(logBuffer: logBuffer)

            do {
                let boundHTTPPort = try await httpServer.start()
                print("AfterTalk Retro HTTP Proxy started")
                print("  Listen:     http://\(httpConfig.bindHost):\(boundHTTPPort)")
                print("  Mode:       \(httpConfig.transformMode.displayLabel)")
                if httpConfig.transformMode == .wayback {
                    print("  Wayback:    \(httpConfig.waybackDate)")
                }
                print("  HTTPS Upgr: \(httpConfig.upgradeHTTPToHTTPS ? "enabled" : "disabled")")

                if !tlsRules.isEmpty {
                    let boundTLS = try await tlsBridge.start(rules: tlsRules)
                    print("AfterTalk Retro TLS Bridge started (\(boundTLS.count) listener(s))")
                    for rule in tlsRules where rule.enabled {
                        let actual = boundTLS[rule.id] ?? rule.localPort
                        print("  Forward:    \(rule.localHost):\(actual) -> \(rule.remoteEndpoint) [\(rule.startTLS.displayLabel)]")
                    }
                }

                print("Press Ctrl+C to stop.")
                fflush(nil)

                await CLIServerTelemetry.withHeartbeat {
                    await ProxyCommand.waitForShutdownSignal()
                }
                print("\nShutting down Retro Proxy...")
                fflush(nil)
                await httpServer.stop()
                await tlsBridge.stop()
            } catch {
                await httpServer.stop()
                await tlsBridge.stop()
                throw error
            }
        }
    }

    // MARK: - `aft proxy http`

    struct HTTP: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "http",
            abstract: "Run the Retro HTTP Proxy (HTTP/1.0-1.1 -> modern HTTPS)"
        )

        @OptionGroup var parent: ProxyCommand
        @OptionGroup var httpOptions: HTTPProxyOptions

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let httpConfig = try httpOptions.makeConfiguration()

            let logBuffer = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity) { entry in
                ProxyCommand.printLogEntry(entry)
            }

            let httpServer = RetroHTTPProxyServer(configuration: httpConfig, logBuffer: logBuffer)
            do {
                let boundPort = try await httpServer.start()
                print("AfterTalk Retro HTTP Proxy listening on \(httpConfig.bindHost):\(boundPort)")
                print("  Mode:       \(httpConfig.transformMode.displayLabel)")
                if httpConfig.transformMode == .wayback {
                    print("  Wayback:    \(httpConfig.waybackDate)")
                } else if httpConfig.transformMode == .retro {
                    let codecs = RetroImageTranscoder.isPlatformTranscodingAvailable && httpConfig.transcodeModernImages
                        ? "enabled (max \(httpConfig.maxImageWidth)px)"
                        : "passthrough"
                    print("  Img Transc: \(codecs)")
                }
                print("Press Ctrl+C to stop.")
                fflush(nil)

                await CLIServerTelemetry.withHeartbeat {
                    await ProxyCommand.waitForShutdownSignal()
                }
                print("\nShutting down Retro HTTP Proxy...")
                fflush(nil)
                await httpServer.stop()
            } catch {
                await httpServer.stop()
                throw error
            }
        }
    }

    // MARK: - `aft proxy tls`

    struct TLS: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "tls",
            abstract: "Run the Retro TLS Bridge (plaintext TCP -> modern TLS / STARTTLS)"
        )

        @OptionGroup var parent: ProxyCommand
        @OptionGroup var tlsOptions: TLSBridgeOptions

        @Flag(name: .long, help: "List built-in TLS bridge presets and exit")
        var listPresets: Bool = false

        @Flag(name: .long, help: "Disable upstream X.509 certificate verification (intended for local loopback testing only)")
        var allowInsecureTls: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            if listPresets {
                print("Built-in Retro TLS Bridge presets:")
                for preset in TLSBridgePreset.allCases {
                    let r = preset.makeRule()
                    print("  \(preset.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)) :\(r.localPort) -> \(r.remoteEndpoint) [\(r.startTLS.displayLabel)]")
                }
                return
            }

            let rules = try tlsOptions.parseRules(allowInsecureTLS: allowInsecureTls)
            if rules.isEmpty {
                throw ValidationError("Specify at least one --forward <localPort:remoteHost:remotePort[:starttls]> or --preset <name> (use --list-presets to inspect presets).")
            }

            let logBuffer = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity) { entry in
                ProxyCommand.printLogEntry(entry)
            }

            let tlsBridge = RetroTLSBridgeServer(logBuffer: logBuffer)
            do {
                let boundPorts = try await tlsBridge.start(rules: rules)
                print("AfterTalk Retro TLS Bridge started (\(boundPorts.count) listener(s))")
                for rule in rules where rule.enabled {
                    let actual = boundPorts[rule.id] ?? rule.localPort
                    print("  [\(rule.name)] \(rule.localHost):\(actual) -> \(rule.remoteEndpoint) (\(rule.startTLS.displayLabel))")
                }
                print("Press Ctrl+C to stop.")
                fflush(nil)

                await CLIServerTelemetry.withHeartbeat {
                    await ProxyCommand.waitForShutdownSignal()
                }
                print("\nShutting down Retro TLS Bridge...")
                fflush(nil)
                await tlsBridge.stop()
            } catch {
                await tlsBridge.stop()
                throw error
            }
        }
    }

    // MARK: - Formatting & Signal Handling

    private static func printLogEntry(_ entry: RetroProxyLogEntry) {
        let tag = entry.kind == .httpProxy ? "http" : "tls "
        let bytesPart = entry.bytesTransferred > 0 ? " (\(entry.bytesTransferred) B)" : ""
        print("[\(tag)] \(entry.clientAddress) \(entry.summary) -> \(entry.status)\(bytesPart)")
        fflush(nil)
    }

    private static func waitForShutdownSignal() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)

            let state = ProxyShutdownOnce(continuation: continuation, sources: [sigIntSource, sigTermSource])
            sigIntSource.setEventHandler { state.resume() }
            sigTermSource.setEventHandler { state.resume() }
            sigIntSource.resume()
            sigTermSource.resume()
        }
    }
}

private final class ProxyShutdownOnce: @unchecked Sendable {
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
