// AppleScriptTransport.swift
// AppleScriptEngine
//
// Target specification, event-log models, execution results, abstract transport
// protocol (for dependency-injected unit tests & custom bridges), and concrete
// Program Linking (`PPCToolbox` ADSP & Mac OS 9 `eppc://`) transport implementation.
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 11 (PPC Toolbox).
// - `docs/reverse-engineering/04-ppc-eppc.md` (verified System 7.6.1 / 8.1 / 9.2.2
//   ADSP and `eppc://` TCP 3031 framing, `'LPRT'` exact port resolution, `'timo'` reply gating).

import Foundation
public import AppleTalkCore
public import PPCToolbox

// MARK: - Target & Execution Models

/// Resolved remote (or local-bridge) Classic Mac application target for a `tell` block.
public struct AppleScriptTargetSpec: Equatable, Hashable, Sendable {
    /// Target application port name (e.g. `"Finder"`, `"SimpleText"`).
    public let application: String
    /// Remote host NBP name, `net.node.socket` DDP address, or `eppc://host[:port]` URL.
    /// `nil` falls back to the transport's configured default target host.
    public let machine: String?
    /// AppleTalk zone name (`"*"` when omitted).
    public let zone: String
    /// Optional explicit credentials (e.g. parsed from `eppc://user:pass@host/App`).
    public let auth: PPCAuth?

    public init(
        application: String,
        machine: String? = nil,
        zone: String = "*",
        auth: PPCAuth? = nil
    ) {
        self.application = application
        self.machine = machine
        self.zone = zone.isEmpty ? "*" : zone
        self.auth = auth
    }

    /// Concise human-readable label for Event Log entries (e.g. `Finder @ Power Mac G4`).
    /// Shown in logs, so a password inside an `eppc://` address is left out.
    public var displayLabel: String {
        let application = EPPCURL.redactingPassword(in: application)
        if let machine = machine.map(EPPCURL.redactingPassword(in:)), !machine.isEmpty {
            if zone != "*" && !machine.lowercased().hasPrefix("eppc://") {
                return "\(application) @ \(machine) (\(zone))"
            }
            return "\(application) @ \(machine)"
        }
        return application
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(application.lowercased())
        hasher.combine(machine?.lowercased() ?? "")
        hasher.combine(zone.lowercased())
    }
}

/// A single chronological entry recorded in the AppleScript Event Log during script execution.
public struct AppleScriptEventLogEntry: Equatable, Sendable, Codable {
    /// Event log category.
    public enum Kind: String, Equatable, Sendable, Codable {
        case tell
        case dictionaryLoaded
        case appleEventSent
        case appleEventReply
        case log
        case error
    }

    /// Wall-clock timestamp (`HH:mm:ss` or monotonic label on WASI).
    public let timestamp: String
    /// Entry classification.
    public let kind: Kind
    /// Target application/host label, if applicable.
    public let target: String?
    /// Concise summary line (e.g. `tell application "Finder"`, `'core'/'getd'`, `(* hello *)`).
    public let summary: String
    /// Detailed payload or decoded descriptor representation.
    public let detail: String

    public init(
        timestamp: String,
        kind: Kind,
        target: String? = nil,
        summary: String,
        detail: String = ""
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.target = target
        self.summary = summary
        self.detail = detail
    }
}

/// Structured output returned by ``AppleScriptInterpreter/run(_:transport:defaultTarget:)``.
public struct AppleScriptExecutionResult: Equatable, Sendable {
    /// Final evaluated AppleScript value (from explicit `return` or last executed statement).
    public let value: AppleScriptValue
    /// Compact Classic Mac OS Script Editor result string (preserved for CLI/test backwards compatibility).
    public let formattedResult: String
    /// Messages emitted by `log <expr>` statements in execution order.
    public let logs: [String]
    /// Full chronological Apple Event and script execution log.
    public let eventLog: [AppleScriptEventLogEntry]
    /// Live `'aete'` scripting dictionaries fetched during execution (for pretty-printing & syntax highlighting).
    public let dictionaries: [AETEDictionary]

    public init(
        value: AppleScriptValue,
        logs: [String] = [],
        eventLog: [AppleScriptEventLogEntry] = [],
        dictionaries: [AETEDictionary] = []
    ) {
        self.value = value
        self.formattedResult = value.appleScriptDescription
        self.logs = logs
        self.eventLog = eventLog
        self.dictionaries = dictionaries
    }

    /// Format ``value`` using multi-line indented pretty-printing and resolved `'aete'` dictionary names.
    public func prettyFormattedResult(
        additionalDictionaries: [AETEDictionary] = [],
        indentStep: Int = 2,
        maxInlineWidth: Int = 64
    ) -> String {
        value.prettyAppleScriptDescription(
            dictionaries: dictionaries + additionalDictionaries,
            indentStep: indentStep,
            maxInlineWidth: maxInlineWidth
        )
    }
}

// MARK: - Abstract Transport Protocol

/// Abstraction over Program Linking (AppleTalk ADSP / Mac OS 9 `eppc://`) or mock test
/// responders used by ``AppleScriptInterpreter`` to fetch live `'aete'` dictionaries and
/// dispatch Apple Events.
public protocol AppleScriptSessionTransport: Sendable {
    /// Fetch one or more live `'aete'` scripting dictionaries from `target` (`'ascr'`/`'gdte'`).
    /// Implementations may cache fetched dictionaries for the lifetime of a script run and
    /// return an empty array if the remote application does not implement `GetAETE`.
    func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary]

    /// Why the dictionary that `target` sent can't be read, or `nil` if it has none or it was read.
    func dictionaryProblem(for target: AppleScriptTargetSpec) async -> String?

    /// Send an ``AppleEvent`` to `target` and return the decoded reply event when `expectReply` is true.
    func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to target: AppleScriptTargetSpec,
        expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent?

    /// Close all cached PPC / `eppc://` sessions opened during script execution.
    func closeAll() async
}

// MARK: - Concrete Program Linking Transport (ADSP + Mac OS 9 eppc://)

/// Default target configuration supplied to ``PPCAppleScriptTransport`` when a script's
/// `tell application "<app>"` omits an explicit `of machine "<host>"` clause.
public struct PPCAppleScriptDefaultTarget: Sendable {
    /// Default host NBP name, `net.node.socket` DDP address, or `eppc://host[:port]` URL.
    public let host: String?
    /// Default AppleTalk zone (`"*"` when omitted).
    public let zone: String
    /// The user name and password for ``host`` and ``credentialHosts``. Every other machine that a script names gets
    /// Guest: whoever wrote the script must not choose where a password goes. Credentials in an `eppc://` address of
    /// the script itself are used for that address.
    public let auth: PPCAuth
    /// Other names of ``host``, or the machines that ``auth`` is for when there is none.
    public let credentialHosts: [(machine: String, zone: String)]
    /// Without a ``host``, use ``auth`` for every machine that the script names. Only for a person who gave the
    /// credentials for this very script.
    public let usesAuthForNamedMachines: Bool
    /// Reply timeout per Apple Event.
    public let replyTimeout: Duration

    public init(
        host: String? = nil,
        zone: String = "*",
        auth: PPCAuth = .guest,
        credentialHosts: [(machine: String, zone: String)] = [],
        usesAuthForNamedMachines: Bool = false,
        replyTimeout: Duration = .seconds(30)
    ) {
        self.host = host
        self.zone = zone.isEmpty ? "*" : zone
        self.auth = auth
        self.credentialHosts = credentialHosts
        self.usesAuthForNamedMachines = usesAuthForNamedMachines
        self.replyTimeout = replyTimeout
    }

    /// The credentials for `machine`, which a script named or which is ``host``.
    func auth(for machine: String?, zone: String) -> PPCAuth {
        guard let machine, !machine.isEmpty else { return auth }
        if host?.isEmpty ?? true, usesAuthForNamedMachines { return auth }
        let hosts = credentialHosts + (host.map { [(machine: $0, zone: self.zone)] } ?? [])
        return hosts.contains { Self.isSameMachine(machine, zone, $0.machine, $0.zone) } ? auth : .guest
    }

    /// Whether two ways to name a machine mean the same one: the same host and port of an `eppc://` address, the
    /// same AppleTalk address, or the same name in the same zone. Names don't depend on case (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 7, "Entity Names").
    private static func isSameMachine(_ first: String, _ firstZone: String, _ second: String, _ secondZone: String) -> Bool {
        let isEPPC = [first, second].map { $0.lowercased().hasPrefix("eppc://") }
        guard isEPPC[0] == isEPPC[1] else { return false }
        if isEPPC[0] {
            guard let a = try? EPPCURL.parse(first), let b = try? EPPCURL.parse(second) else { return false }
            return a.host.lowercased() == b.host.lowercased() && a.port == b.port
        }
        if let a = try? AddressParser.parseAddress(first), let b = try? AddressParser.parseAddress(second) {
            return a == b
        }
        return first.lowercased() == second.lowercased() && firstZone.lowercased() == secondZone.lowercased()
    }
}

extension AppleScriptSessionTransport {
    public func dictionaryProblem(for target: AppleScriptTargetSpec) async -> String? { nil }
}

/// Live Program Linking transport connecting ``AppleScriptInterpreter`` directly to real
/// Classic Mac OS hosts (System 7.5.5–Mac OS 9.2.2) over both native AppleTalk ADSP
/// (`PPCToolBox`) and Mac OS 9 `eppc://` (TCP port 3031).
///
/// Caches open authenticated PPC sessions and live `GetAETE` scripting dictionaries per
/// `(application, machine, zone)` target for the duration of a script run so loops inside
/// a `tell` block reuse one session and fetch `'aete'` only once, then closes all sessions
/// cleanly in ``closeAll()``.
public actor PPCAppleScriptTransport: AppleScriptSessionTransport {
    /// Opens the AppleTalk network when a script first reaches a Mac on it (keeps `AppleScriptEngine` decoupled
    /// from CLI/GUI transport openers). The transport closes it.
    public typealias AppleTalkOpener = @Sendable (
        _ replySocket: UInt8, _ setup: AppleTalkClientSetup
    ) async throws -> AppleTalkClient

    /// Factory opening a raw ``EPPCByteStream`` to a Mac OS 9 `eppc://` TCP port 3031 target
    /// (defaults on native platforms to SwiftNIO; on WASI backed by `WASIVNetTCPConnection`).
    public typealias EPPCStreamOpener = @Sendable (_ host: String, _ port: UInt16) async throws -> any EPPCByteStream

    private let defaultTarget: PPCAppleScriptDefaultTarget
    private let openAppleTalk: AppleTalkOpener?
    private let openEPPCStream: EPPCStreamOpener?
    private var cachedDictionaries: [AppleScriptTargetSpec: [AETEDictionary]] = [:]
    private var dictionaryProblems: [AppleScriptTargetSpec: String] = [:]
    private var adspSessions: [AppleScriptTargetSpec: (session: PPCSession, io: any AppleTalkDatagramIO)] = [:]
    private var eppcSessions: [AppleScriptTargetSpec: EPPCClient] = [:]
    private var nextLocalSocket: UInt8 = 0xA0

    /// Create a live Program Linking transport.
    /// - Parameters:
    ///   - defaultTarget: Fallback host, zone, and Users & Groups auth when a `tell` block omits `of machine`.
    ///   - openAppleTalk: Optional closure opening an AppleTalk datagram transport for ADSP targets.
    ///   - openEPPCStream: Optional closure opening a TCP stream for `eppc://` targets (defaults to native NIO off WASI).
    public init(
        defaultTarget: PPCAppleScriptDefaultTarget = PPCAppleScriptDefaultTarget(),
        openAppleTalk: AppleTalkOpener? = nil,
        openEPPCStream: EPPCStreamOpener? = nil
    ) {
        self.defaultTarget = defaultTarget
        self.openAppleTalk = openAppleTalk
        self.openEPPCStream = openEPPCStream
    }

    public func fetchDictionaries(for target: AppleScriptTargetSpec) async throws -> [AETEDictionary] {
        let key = normalizedTarget(target)
        if let cached = cachedDictionaries[key] {
            return cached
        }
        // Query live GetAETE ('ascr'/'gdte', language 0 = Roman/English).
        // Some non-scriptable Classic apps reply with errAEEventNotHandled (-1708);
        // treat that gracefully as an empty dictionary so Standard/Core fallback still works.
        do {
            guard let reply = try await sendAppleEvent(.getAETE(languageCode: 0), to: key, expectReply: true) else {
                cachedDictionaries[key] = []
                return []
            }
            if let errn = reply.errorNumber, errn != 0 {
                cachedDictionaries[key] = []
                return []
            }
            var dicts: [AETEDictionary] = []
            do {
                dicts = try AETEDecoder.decodeFromReply(reply)
            } catch {
                // The standard commands work without the dictionary, so the script goes on.
                dictionaryProblems[key] = error.localizedDescription
            }
            cachedDictionaries[key] = dicts
            return dicts
        } catch {
            // Do not fail the script if GetAETE itself isn't supported by the target app;
            // propagate transport/auth failures directly.
            if case AppleScriptError.transportError = error {
                throw error
            }
            if error is PPCError {
                throw error
            }
            cachedDictionaries[key] = []
            return []
        }
    }

    public func dictionaryProblem(for target: AppleScriptTargetSpec) -> String? {
        dictionaryProblems[normalizedTarget(target)]
    }

    public func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to target: AppleScriptTargetSpec,
        expectReply: Bool
    ) async throws -> PPCToolbox.AppleEvent? {
        let key = normalizedTarget(target)
        guard let rawMachine = key.machine, !rawMachine.isEmpty else {
            throw AppleScriptError.transportError(
                message: "No target host specified for application '\(EPPCURL.redactingPassword(in: key.application))'. Add `of machine \"<host>\"` or select a Target Host."
            )
        }

        // Route Mac OS 9 eppc:// URLs over TCP port 3031 (native SwiftNIO or injected WASI virtual TCP).
        if rawMachine.lowercased().hasPrefix("eppc://") {
            let client = try await getOrOpenEPPCSession(for: key, eppcURLString: rawMachine)
            do {
                return try await client.sendAppleEvent(
                    event,
                    expectReply: expectReply,
                    throwOnReplyError: false,
                    replyTimeout: defaultTarget.replyTimeout
                )
            } catch let error as AEDescCodecError where error.isUnencodableText {
                throw error // Nothing was sent, so the session is as good as before.
            } catch {
                // Errors in a reply are not thrown here, so this session has failed: a timeout closes it, and the
                // application may have quit. Forget it, so that the script's next event opens a new one.
                if eppcSessions[key] === client { eppcSessions[key] = nil }
                await client.close()
                throw error
            }
        }

        // Route Classic AppleTalk ADSP targets via PPCClient.
        let session = try await getOrOpenADSPSession(for: key, machine: rawMachine)
        do {
            return try await session.sendAppleEvent(
                event,
                expectReply: expectReply,
                throwOnReplyError: false,
                replyTimeout: defaultTarget.replyTimeout
            )
        } catch let error as AEDescCodecError where error.isUnencodableText {
            throw error
        } catch {
            // As above.
            if let failed = adspSessions[key], failed.session === session {
                adspSessions[key] = nil
                await session.end()
                await failed.io.close()
            }
            throw error
        }
    }

    public func closeAll() async {
        for (_, pair) in adspSessions {
            await pair.session.end()
            await pair.io.close()
        }
        adspSessions.removeAll()
        for (_, client) in eppcSessions {
            await client.close()
        }
        eppcSessions.removeAll()
        cachedDictionaries.removeAll()
    }

    // MARK: - Session Management

    private func normalizedTarget(_ target: AppleScriptTargetSpec) -> AppleScriptTargetSpec {
        // Support `tell application "eppc://user:pass@host:3031/Finder"` directly
        if target.application.lowercased().hasPrefix("eppc://"),
           let parsed = try? EPPCURL.parse(target.application) {
            let app = parsed.applicationName ?? "Finder"
            let auth: PPCAuth? = {
                if let user = parsed.username, !user.isEmpty {
                    return .registeredUser(username: user, password: parsed.password ?? "")
                }
                return target.auth ?? defaultTarget.auth(for: target.application, zone: target.zone)
            }()
            // An IPv6 address needs its brackets (RFC 3986, section 3.2.2).
            let host = parsed.host.contains(":") ? "[\(parsed.host)]" : parsed.host
            return AppleScriptTargetSpec(
                application: app,
                machine: "eppc://\(host):\(parsed.port)",
                zone: target.zone,
                auth: auth
            )
        }

        let machine = (target.machine?.isEmpty == false) ? target.machine : defaultTarget.host
        let zone = target.zone == "*" ? defaultTarget.zone : target.zone
        return AppleScriptTargetSpec(
            application: target.application,
            machine: machine,
            zone: zone,
            auth: target.auth ?? defaultTarget.auth(for: machine, zone: zone)
        )
    }

    private func allocateSocket() -> UInt8 {
        let sock = nextLocalSocket
        nextLocalSocket = nextLocalSocket >= 0xFE ? 0xA0 : nextLocalSocket &+ 1
        return sock
    }

    private func getOrOpenEPPCSession(
        for key: AppleScriptTargetSpec,
        eppcURLString: String
    ) async throws -> EPPCClient {
        if let existing = eppcSessions[key] {
            return existing
        }
        let parsed = try EPPCURL.parse(eppcURLString)
        let effectiveApp = parsed.applicationName ?? key.application
        let effectiveAuth: PPCAuth = {
            if let user = parsed.username, !user.isEmpty {
                // The address of the default host may hold the name alone.
                if parsed.password == nil, case .registeredUser(user, _)? = key.auth { return key.auth ?? .guest }
                return .registeredUser(username: user, password: parsed.password ?? "")
            }
            return key.auth ?? .guest
        }()

        let host = parsed.host
        let port = parsed.port
        let streamFactory: @Sendable () async throws -> any EPPCByteStream
        if let customOpener = openEPPCStream {
            streamFactory = { try await customOpener(host, port) }
        } else {
            #if !os(WASI)
            streamFactory = { try await EPPCClient.openStream(host: host, port: port) }
            #else
            throw AppleScriptError.transportError(
                message: "TCP/IP eppc:// stream opener was not configured for \(host):\(port)."
            )
            #endif
        }

        // Per docs/reverse-engineering/04-ppc-eppc.md §2.3–§2.4:
        // Resolve the exact server-advertised PPCPortRec on a dedicated 'LPRT' connection
        // because Mac OS 9.2.2 closes TCP 3031 after 'LRSP' and rejects wildcard "=" on 'SREQ'.
        let targetPort = try await EPPCClient.resolvePort(
            named: effectiveApp,
            streamFactory: streamFactory
        )
        let sessionStream = try await streamFactory()
        let client = try await EPPCClient.connect(stream: sessionStream)
        do {
            try await client.startSession(targetPort: targetPort, auth: effectiveAuth)
        } catch {
            await client.close()
            throw error
        }
        eppcSessions[key] = client
        return client
    }

    private func getOrOpenADSPSession(
        for key: AppleScriptTargetSpec,
        machine: String
    ) async throws -> PPCSession {
        if let existing = adspSessions[key] {
            return existing.session
        }
        guard let opener = openAppleTalk else {
            throw AppleScriptError.transportError(
                message: "AppleTalk ADSP transport is not configured. Specify an interface/transport or use eppc://."
            )
        }
        let replySocket = allocateSocket()
        let client = try await opener(replySocket, PPCClient.clientSetup(host: machine, zone: key.zone))
        let io = client.io, localAddr = client.address
        do {
            guard let destAddr = try await PPCClient.findHost(machine, zone: key.zone, using: client) else {
                let place = key.zone == "*" ? "" : " in zone '\(key.zone)'"
                throw AppleScriptError.transportError(message: "Could not find PPCToolBox host '\(machine)'\(place).")
            }

            // Query 'LPRT' first for exact Classic Mac OS PPCPortRec (`04-ppc-eppc.md` §2.4).
            // Self-addressing single-socket transports (such as WASI `WASINodeSocketIO` and macOS
            // `XPCDDPDatagramIO`) bind one DDP socket per IO handle, so `resolvePort` opens its
            // own socket handle while the long-lived ADSP session uses `io`'s bound `localAddr.socket`.
            let targetPort: PPCPortRec
            let sessionLocalSocket: UInt8
            if io is any AppleTalkSelfAddressingIO {
                let portClient = try await opener(allocateSocket(), AppleTalkClientSetup())
                do {
                    targetPort = try await PPCClient.resolvePort(
                        named: key.application,
                        at: destAddr,
                        over: portClient.io,
                        localSocket: portClient.socket
                    )
                } catch {
                    await portClient.io.close()
                    throw error
                }
                await portClient.io.close()
                sessionLocalSocket = localAddr.socket
            } else {
                targetPort = try await PPCClient.resolvePort(
                    named: key.application,
                    at: destAddr,
                    over: io,
                    localSocket: allocateSocket()
                )
                sessionLocalSocket = allocateSocket()
            }
            let session = try await PPCClient.connect(
                to: destAddr,
                port: targetPort,
                auth: key.auth ?? .guest,
                over: io,
                localSocket: sessionLocalSocket
            )
            adspSessions[key] = (session: session, io: io)
            return session
        } catch {
            await io.close()
            throw error
        }
    }
}
