// StandaloneMCPBackend+PPC.swift
// AfterTalkMCP
//
// Program Linking / PPC Toolbox remote Apple Event tools (`ppc_list_ports`,
// `ppc_get_dictionary`, `ppc_send_event`) over native AppleTalk ADSP (`PPCToolBox`)
// and Mac OS 9 `eppc://` TCP 3031.

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AFPSession
import AppleTalkCore
import AfterTalkClient
import AppleScriptEngine
import PPCToolbox
import Shared
import ClassicMacFormats
import Utilities

extension StandaloneMCPBackend {

    // MARK: - Program Linking / PPC Toolbox (`ppc_*`)

    /// The address of `target`, an AppleTalk address or the name of a host with Program Linking.
    private static func resolvePPCDestination(_ target: String, client: AppleTalkClient) async throws -> AppleTalkAddress {
        let parsed = NBPNameParser.parse(target, defaultType: PPCConstants.nbpType)
        if let address = try await PPCClient.findHost(parsed.object, zone: parsed.zone, using: client) { return address }
        throw AfterTalkMCPError.invalidArgument("Could not find PPCToolBox host '\(parsed.object)'\(parsed.zone == "*" ? "" : " in zone '\(parsed.zone)'").")
    }

    private static func setupForPPC(_ target: String) -> AppleTalkClientSetup {
        let parsed = NBPNameParser.parse(target, defaultType: PPCConstants.nbpType)
        return PPCClient.clientSetup(host: parsed.object, zone: parsed.zone)
    }

    /// Links to the program `portName` on `target` over AppleTalk for as long as `body` runs.
    private func withPPCSession<T: Sendable>(
        target: String,
        portName: String,
        transport: TransportSpec?,
        auth: PPCAuth,
        _ body: (PPCSession) async throws -> T
    ) async throws -> T {
        try await withClient(transport: transport, replySocket: 0x24, setup: Self.setupForPPC(target)) { client in
            let destination = try await Self.resolvePPCDestination(target, client: client)
            let ports = (try? await PPCClient.listPorts(on: destination, over: client.io, localSocket: client.socket)) ?? []
            let connection = try await ADSPConnection.connect(
                to: destination,
                over: client.io,
                localSocket: client.anotherSocket(0x25),
                closeIOOnTeardown: false
            )
            return try await withCleanup({ await connection.close() }) {
                let session = try await PPCClient.startSession(
                    over: connection,
                    targetPort: Self.matchPortRec(named: portName, from: ports),
                    auth: auth
                )
                return try await withCleanup({ await session.end() }) {
                    try await body(session)
                }
            }
        }
    }

    /// Links to the program `portName` on a Mac OS 9 host over TCP for as long as `body` runs.
    private func withEPPCSession<T: Sendable>(
        host: String,
        port: UInt16,
        portName: String,
        auth: PPCAuth,
        _ body: (EPPCClient) async throws -> T
    ) async throws -> T {
        let targetPort = try await EPPCClient.resolvePort(named: portName, host: host, port: port)
        let client = try await EPPCClient.connect(host: host, port: port)
        return try await withCleanup({ await client.close() }) {
            try await client.startSession(targetPort: targetPort, auth: auth)
            return try await body(client)
        }
    }

    private static func matchPortRec(named portName: String, from ports: [PortInfoRec]) -> PPCPortRec {
        if let match = PPCClient.matchPort(named: portName, in: ports) {
            return match
        }
        return PPCPortRec(name: portName, kind: .string("MACSep01"))
    }

    public func ppcListPorts(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        _ = credentials
        if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(target, transport: transport) {
            let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
            let ports = try await withCleanup({ await client.close() }) { try await client.listPorts() }
            return Self.encodePPCPorts(target: target, ports: ports)
        }

        let ports = try await withClient(transport: transport, replySocket: 0x24, setup: Self.setupForPPC(target)) { client in
            let destination = try await Self.resolvePPCDestination(target, client: client)
            return try await PPCClient.listPorts(on: destination, over: client.io, localSocket: client.socket)
        }
        return Self.encodePPCPorts(target: target, ports: ports)
    }

    public func ppcGetDictionary(
        target: String,
        portName: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        language: Int16
    ) async throws -> Value {
        let auth = Self.resolvePPCAuth(credentials)
        if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(target, transport: transport) {
            let getAETE = AppleEvent(
                eventClass: AEConstants.classAppleScript,
                eventID: AEConstants.eventGetAETE,
                parameters: [AERecordField(keyword: AEConstants.keyDirectObject, value: .int32(Int32(language)))]
            )
            let reply = try await withEPPCSession(host: eppcHost, port: eppcPort, portName: portName, auth: auth) {
                try await $0.sendAppleEvent(getAETE, expectReply: true)
            }
            guard let reply else {
                throw AfterTalkMCPError.operationFailed("'\(portName)' did not reply to the Get AETE Apple Event.")
            }
            if let error = reply.errorNumber, error != 0 {
                throw PPCError.appleEventError(code: error, message: reply.errorString)
            }
            let dicts = try AETEDecoder.decodeFromReply(reply)
            return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
        }

        let dicts = try await withPPCSession(target: target, portName: portName, transport: transport, auth: auth) {
            try await $0.fetchDictionary(languageCode: language)
        }
        return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
    }

    public func ppcSendEvent(
        target: String,
        portName: String,
        eventClass: String,
        eventID: String,
        parameters: [String: Value]?,
        waitReply: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        guard let eventClassCode = AEFourCC(macRoman: eventClass), let eventIDCode = AEFourCC(macRoman: eventID) else {
            throw AfterTalkMCPError.invalidArgument("'event_class' and 'event_id' must be 4-character codes (e.g. 'aevt'/'oapp').")
        }
        let auth = Self.resolvePPCAuth(credentials)
        var aeParams: [AERecordField] = []
        for (key, value) in (parameters ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let keyword = AEFourCC(macRoman: key) else {
                throw AfterTalkMCPError.invalidArgument("Parameter keyword '\(key)' must be a 4-character code (e.g. '----').")
            }
            aeParams.append(AERecordField(keyword: keyword, value: try Self.valueToAEDesc(value)))
        }
        let event = AppleEvent(
            eventClass: eventClassCode,
            eventID: eventIDCode,
            parameters: aeParams
        )

        return try await coordinator.withExclusiveAccess(for: "ppc:\(target)") {
            if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(target, transport: transport) {
                let reply = try await self.withEPPCSession(host: eppcHost, port: eppcPort, portName: portName, auth: auth) {
                    try await $0.sendAppleEvent(event, expectReply: waitReply)
                }
                return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
            }

            let reply = try await self.withPPCSession(target: target, portName: portName, transport: transport, auth: auth) {
                try await $0.sendAppleEvent(event, expectReply: waitReply)
            }
            return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
        }
    }

    // MARK: - PPC Helpers

    /// Credentials for a Program Linking session: the `credentials` argument, else guest.
    private static func resolvePPCAuth(_ ref: CredentialRef?) -> PPCAuth {
        guard let ref else { return .guest }
        let r = ref.resolve()
        if r.isGuest { return .guest }
        return .registeredUser(username: r.username ?? "", password: r.password ?? "")
    }

    private static func isEPPCURL(_ target: String) -> Bool {
        target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("eppc://")
    }

    /// Host and port of an `eppc://` target or `tcp` transport, or `nil` for an AppleTalk target.
    static func parseEPPCTarget(_ target: String, transport: TransportSpec?) throws -> (host: String, port: UInt16)? {
        if isEPPCURL(target) {
            let url = try EPPCURL.parse(target)
            // Targets are shown in the activity log, so a login has its own argument.
            guard url.username == nil, url.password == nil else {
                throw AfterTalkMCPError.invalidArgument("Pass the user name and password in 'credentials', not in the eppc:// target.")
            }
            return (url.host, url.port)
        }
        if transport?.type?.lowercased() == "tcp" {
            return (transport?.host ?? target, transport?.port ?? PPCConstants.defaultEPPCPort)
        }
        return nil
    }

    private static func encodePPCPorts(target: String, ports: [PortInfoRec]) -> Value {
        .object([
            "target": .string(target),
            "count": .int(ports.count),
            "ports": .array(ports.map { p in
                .object([
                    "name": .string(p.port.name),
                    "type": .string(p.port.kind.summary),
                    "auth_required": .bool(p.authRequired),
                ])
            }),
        ])
    }

    private static func encodeAETEDictionaries(target: String, portName: String, dicts: [AETEDictionary]) -> Value {
        let suites: [Value] = dicts.flatMap(\.suites).map { suite in
            .object([
                "name": .string(suite.name),
                "code": .string(suite.suiteID.description),
                "description": .string(suite.description),
                "events": .array(suite.events.map { ev in
                    .object([
                        "name": .string(ev.name),
                        "description": .string(ev.description),
                        "event_class": .string(ev.eventClass.description),
                        "event_id": .string(ev.eventID.description),
                        "parameters": .array(ev.parameters.map { param in
                            .object([
                                "name": .string(param.name),
                                "keyword": .string(param.keyword.description),
                                "type": .string(param.type.description),
                                "optional": .bool(param.isOptional),
                            ])
                        }),
                    ])
                }),
                "classes": .array(suite.classes.map { cls in
                    .object(["name": .string(cls.name), "code": .string(cls.classID.description)])
                }),
            ])
        }
        return .object([
            "target": .string(target),
            "port_name": .string(portName),
            "suite_count": .int(suites.count),
            "suites": .array(suites),
        ])
    }

    /// Converts an `MCP.Value` into an Apple Event descriptor, supporting both native JSON
    /// primitives and explicit typed descriptors (`{"type": "type"|"enum"|"raw", "value": "..."}`,
    /// or `{"reco": {...}}` for `AERecord`).
    /// - Throws: When a typed descriptor can't be converted. Sent as something else, it would be a parameter
    ///   that the caller did not mean.
    static func valueToAEDesc(_ val: Value) throws -> PPCToolbox.AEDesc {
        switch val {
        case .string(let s): return .text(s)
        // `typeSInt32` ('long'), or `typeSInt64` ('comp') for a number that does not fit
        // (*Inside Macintosh: Interapplication Communication*, ch. 3, "Descriptor types").
        case .int(let i): return Int32(exactly: i).map { .int32($0) } ?? .int64(Int64(i))
        case .double(let d): return .float64(d)
        case .bool(let b): return .boolean(b)
        case .array(let arr): return .list(try arr.map { try valueToAEDesc($0) })
        case .object(let dict):
            // No record has the field "value", which is longer than a keyword.
            if let typeTag = dict["type"]?.stringValue, let value = dict["value"] {
                let rawVal = value.stringValue
                switch typeTag.lowercased() {
                case "type", "enum":
                    guard let rawVal, let code = AEFourCC(macRoman: rawVal) else {
                        throw AfterTalkMCPError.invalidArgument(
                            "The value of a '\(typeTag)' must be a 4-character code, with its spaces (e.g. 'snd ')."
                        )
                    }
                    return typeTag.lowercased() == "type" ? .type(code) : .enumerated(code)
                default:
                    guard let type = AEFourCC(macRoman: typeTag), let rawVal, let decoded = Data(base64Encoded: rawVal) else {
                        throw AfterTalkMCPError.invalidArgument(
                            "A typed value needs a 4-character 'type' and its bytes as base64 in 'value'."
                        )
                    }
                    return .raw(type: type, data: decoded)
                }
            }
            return .record(try dict.sorted(by: { $0.key < $1.key }).map { key, value in
                guard let keyword = AEFourCC(macRoman: key) else {
                    throw AfterTalkMCPError.invalidArgument("The record field '\(key)' must be a 4-character code.")
                }
                return AERecordField(keyword: keyword, value: try valueToAEDesc(value))
            })
        default:
            return .text("\(val)")
        }
    }

    static func encodeAppleEventReply(eventClass: String, eventID: String, reply: PPCToolbox.AppleEvent?) -> Value {
        guard let reply else {
            return .object(["event_class": .string(eventClass), "event_id": .string(eventID), "reply": .null])
        }
        // The remote Mac chooses the keywords and may repeat one; the first value wins, as in
        // `AppleEvent.parameter(for:)`.
        let params: [String: Value] = Dictionary(
            reply.parameters.map { ($0.keyword.description, .string("\($0.value)")) },
            uniquingKeysWith: { first, _ in first }
        )
        return .object([
            "event_class": .string(eventClass),
            "event_id": .string(eventID),
            "reply_class": .string(reply.eventClass.description),
            "reply_id": .string(reply.eventID.description),
            "parameters": .object(params),
        ])
    }

    // MARK: - AppleScript Interpreter (`applescript_run`)

    public func applescriptRun(
        script: String,
        defaultTarget: String?,
        zone: String?,
        checkOnly: Bool,
        timeoutSeconds: Double,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        if checkOnly {
            switch AppleScriptParser.checkSyntax(script) {
            case .success(let program):
                return .object([
                    "ok": .bool(true),
                    "check_only": .bool(true),
                    "statement_count": .int(program.statements.count),
                    "note": program.uncheckedNote.map { .string($0) } ?? .null,
                    "result": .string(""),
                    "logs": .array([]),
                    "event_log": .array([]),
                ])
            case .failure(let err):
                return Self.encodeAppleScriptError(err, checkOnly: true)
            }
        }

        let auth = Self.resolvePPCAuth(credentials)
        let effectiveZone = (zone?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? zone!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "*"

        let effectiveDefaultHost: String? = try {
            if let defaultTarget, !defaultTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(defaultTarget, transport: transport) {
                    return "eppc://\(eppcHost):\(eppcPort)"
                }
                return defaultTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if transport?.type?.lowercased() == "tcp", let host = transport?.host, !host.isEmpty {
                let port = transport?.port ?? PPCConstants.defaultEPPCPort
                return "eppc://\(host):\(port)"
            }
            return nil
        }()

        let transportSpec = transport
        let replyTimeout = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let ppcTransport = PPCAppleScriptTransport(
            defaultTarget: PPCAppleScriptDefaultTarget(
                host: effectiveDefaultHost,
                zone: effectiveZone,
                auth: auth,
                usesAuthForNamedMachines: true,
                replyTimeout: replyTimeout
            ),
            openAppleTalk: { replySocket, setup in
                try await self.openClient(transport: transportSpec, replySocket: replySocket, setup: setup)
            }
        )

        let program: AppleScriptProgram
        do {
            program = try AppleScriptParser.parse(script)
        } catch let asErr as AppleScriptError {
            return Self.encodeAppleScriptError(asErr, checkOnly: false)
        }
        let report = await AppleScriptInterpreter.report(program, transport: ppcTransport)
        do {
            let execResult = try report.outcome.get()
            return .object([
                "ok": .bool(true),
                "check_only": .bool(false),
                "result": .string(execResult.formattedResult),
                "pretty_result": .string(execResult.prettyFormattedResult()),
                "result_value": Self.encodeAppleScriptValue(execResult.value),
                "logs": .array(execResult.logs.map { .string($0) }),
                "event_log": .array(execResult.eventLog.map(Self.encodeAppleScriptLogEntry)),
            ])
        } catch let asErr as AppleScriptError {
            return Self.encodeAppleScriptError(asErr, checkOnly: false, logs: report.logs, eventLog: report.eventLog)
        }
    }

    private static func encodeAppleScriptError(
        _ error: AppleScriptError,
        checkOnly: Bool,
        logs: [String] = [],
        eventLog: [AppleScriptEventLogEntry] = []
    ) -> Value {
        var errObj: [String: Value] = [
            "message": .string(error.localizedDescription),
            "number": .int(Int(error.errorNumber)),
        ]
        if let loc = error.location {
            errObj["line"] = .int(loc.line)
            errObj["column"] = .int(loc.column)
        }
        return .object([
            "ok": .bool(false),
            "check_only": .bool(checkOnly),
            "result": .string(""),
            "logs": .array(logs.map { .string($0) }),
            "event_log": .array(eventLog.map(encodeAppleScriptLogEntry)),
            "error": .object(errObj),
        ])
    }

    private static func encodeAppleScriptLogEntry(_ entry: AppleScriptEventLogEntry) -> Value {
        .object([
            "timestamp": .string(entry.timestamp),
            "kind": .string(entry.kind.rawValue),
            "target": entry.target.map { .string($0) } ?? .null,
            "summary": .string(entry.summary),
            "detail": .string(entry.detail),
        ])
    }

    private static func encodeAppleScriptValue(_ value: AppleScriptValue) -> Value {
        switch value {
        case .null, .missingValue: return .null
        case .boolean(let b): return .bool(b)
        case .integer(let i): return .int(Int(clamping: i))
        case .real(let d): return .double(d)
        case .string(let s): return .string(s)
        case .list(let items): return .array(items.map(encodeAppleScriptValue))
        case .record(let fields):
            var dict: [String: Value] = [:]
            for (k, v) in fields {
                dict[k] = encodeAppleScriptValue(v)
            }
            return .object(dict)
        case .objectSpecifier(let spec): return .string(spec.appleScriptDescription)
        case .typeCode(let c), .enumerated(let c): return .string(c.description)
        case .alias(let d): return .string("alias(\(d.count) bytes)")
        case .raw(let t, let d): return .string("\(t.quotedDescription)(\(d.count) bytes)")
        }
    }

    // MARK: - Program Linking Clipboard (`ppc_clipboard_get` / `ppc_clipboard_set`)

    public func ppcClipboardGet(
        target: String,
        portName: String?,
        requestedType: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, image: Tool.Content?) {
        let effectivePort = (portName?.isEmpty == false) ? portName! : "Finder"
        let auth = Self.resolvePPCAuth(credentials)
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let reqType: AEFourCC?
        switch requestedType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case nil, "", "auto": reqType = nil
        case "text": reqType = AEConstants.typeChar
        case "pict", "image": reqType = AEConstants.typePICT
        case let other?:
            throw AfterTalkMCPError.invalidArgument("Invalid requested_type '\(other)'. Expected 'auto', 'text', or 'pict'.")
        }

        let content: MacClipboardContent
        if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(target, transport: transport) {
            content = try await withEPPCSession(host: eppcHost, port: eppcPort, portName: effectivePort, auth: auth) {
                try await $0.getClipboard(requestedType: reqType, timeout: timeoutDur)
            }
        } else {
            content = try await withPPCSession(target: target, portName: effectivePort, transport: transport, auth: auth) {
                try await $0.getClipboard(requestedType: reqType, timeout: timeoutDur)
            }
        }
        return Self.encodeClipboardPayload(content, target: target, protocolName: "ppc", portName: effectivePort)
    }

    public func ppcClipboardSet(
        target: String,
        portName: String?,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let content = try Self.buildMCPClipboardContent(text: text, imagePath: try imagePath.map(resolveLocalPath), imageBase64: imageBase64)
        let effectivePort = (portName?.isEmpty == false) ? portName! : "Finder"
        let auth = Self.resolvePPCAuth(credentials)
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let preferImage = content.hasImage && !content.hasText

        if let (eppcHost, eppcPort) = try Self.parseEPPCTarget(target, transport: transport) {
            try await withEPPCSession(host: eppcHost, port: eppcPort, portName: effectivePort, auth: auth) {
                try await $0.setClipboard(content, preferImage: preferImage, timeout: timeoutDur)
            }
        } else {
            try await withPPCSession(target: target, portName: effectivePort, transport: transport, auth: auth) {
                try await $0.setClipboard(content, preferImage: preferImage, timeout: timeoutDur)
            }
        }
        return .object([
            "ok": .bool(true),
            "target": .string(target),
            "port_name": .string(effectivePort),
            "protocol": .string("ppc"),
            "summary": .string(content.summaryDescription),
            "has_text": .bool(content.hasText),
            "has_image": .bool(content.hasImage),
        ])
    }

    // MARK: - Shared MCP Clipboard Helpers

    internal static func buildMCPClipboardContent(
        text: String?,
        imagePath: String?,
        imageBase64: String?
    ) throws -> MacClipboardContent {
        var pngData: Data?
        var rawFlavors: [MacScrapFlavor] = []

        if let imagePath, !imagePath.isEmpty {
            let data = try readLocalFile(imagePath)
            if MacPNGDecoder.looksLikePNG(data) {
                pngData = data
            } else if let picture = MacPICTDecoder.pictureData(in: data) {
                rawFlavors.append(MacScrapFlavor(type: MacScrapFlavor.typePICT, data: picture))
            } else {
                throw AfterTalkMCPError.invalidArgument("File at '\(imagePath)' is neither a PNG nor a QuickDraw PICT image.")
            }
        } else if let imageBase64, !imageBase64.isEmpty {
            guard let decoded = Data(base64Encoded: imageBase64, options: .ignoreUnknownCharacters) else {
                throw AfterTalkMCPError.invalidArgument("image_base64 is not valid base64 data.")
            }
            if MacPNGDecoder.looksLikePNG(decoded) {
                pngData = decoded
            } else if let picture = MacPICTDecoder.pictureData(in: decoded) {
                rawFlavors.append(MacScrapFlavor(type: MacScrapFlavor.typePICT, data: picture))
            } else {
                throw AfterTalkMCPError.invalidArgument("image_base64 payload is neither PNG nor QuickDraw PICT.")
            }
        }

        let content = MacClipboardContent(text: text, pngImage: pngData, rawFlavors: rawFlavors)
        guard !content.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Provide at least one of 'text', 'image_path', or 'image_base64'.")
        }
        return content
    }

    internal static func encodeClipboardPayload(
        _ content: MacClipboardContent,
        target: String,
        protocolName: String,
        portName: String? = nil
    ) -> (payload: Value, image: Tool.Content?) {
        var obj: [String: Value] = [
            "ok": .bool(true),
            "target": .string(target),
            "protocol": .string(protocolName),
            "is_empty": .bool(content.isEmpty),
            "has_text": .bool(content.hasText),
            "has_image": .bool(content.imageFile != nil),
            "summary": .string(content.summaryDescription),
            "flavors": .array(content.rawFlavors.map {
                .object([
                    "type": .string($0.typeCode),
                    "bytes": .int($0.data.count),
                ])
            }),
        ]
        if let portName {
            obj["port_name"] = .string(portName)
        }
        if let text = content.text {
            obj["text"] = .string(text)
        }
        if let w = content.imageWidth, let h = content.imageHeight {
            obj["image_width"] = .int(w)
            obj["image_height"] = .int(h)
        }
        if let png = content.pngImage {
            obj["png_bytes"] = .int(png.count)
        } else if let jpeg = content.jpegImage {
            obj["jpeg_bytes"] = .int(jpeg.count)
        }
        return (.object(obj), content.imageFile.map { .image($0.data, mimeType: $0.mimeType) })
    }
}
#endif
