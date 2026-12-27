// StandaloneMCPBackend+PPC.swift
// AfterTalkMCP
//
// Program Linking / PPC Toolbox remote Apple Event tools (`ppc_list_ports`,
// `ppc_get_dictionary`, `ppc_send_event`) over native AppleTalk ADSP (`PPCToolBox`)
// and Mac OS 9 `eppc://` TCP 3031.

#if !os(WASI)
import Foundation
public import MCP
import AFPSession
import AppleTalkCore
import AfterTalkClient
import PPCToolbox
import Shared

extension StandaloneMCPBackend {

    // MARK: - Program Linking / PPC Toolbox (`ppc_*`)

    private func resolvePPCDestination(
        target: String,
        zone: String,
        opened: OpenedAppleTalkIO,
        replySocket: UInt8
    ) async throws -> AppleTalkAddress {
        if let addr = try? AppleTalkAddressParser.parse(target) {
            return addr
        }
        let (localAddr, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: opened.interface,
            io: opened.io,
            replySocket: replySocket,
            fetchZoneList: false,
            probeTimeout: .milliseconds(350)
        )
        let hosts = try await PPCClient.discoverHosts(
            io: opened.io,
            localAddress: localAddr,
            replySocket: replySocket,
            zone: zone,
            timeout: .seconds(3)
        )
        if let match = hosts.first(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame }) {
            return match.address
        }
        throw AfterTalkMCPError.invalidArgument("Could not find PPCToolBox host '\(target)' in zone '\(zone)'.")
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
        if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
            let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
            do {
                let ports = try await client.listPorts()
                await client.close()
                return Self.encodePPCPorts(target: target, ports: ports)
            } catch {
                await client.close()
                throw error
            }
        }

        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x24)
        do {
            let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
            let dest = try await resolvePPCDestination(
                target: parsedTarget.object,
                zone: parsedTarget.zone,
                opened: opened,
                replySocket: 0x24
            )
            let ports = try await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)
            await opened.io.close()
            return Self.encodePPCPorts(target: target, ports: ports)
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func ppcGetDictionary(
        target: String,
        portName: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        language: Int16
    ) async throws -> Value {
        let auth = Self.resolvePPCAuth(credentials)
        if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
            let portRec = try await EPPCClient.resolvePort(named: portName, host: eppcHost, port: eppcPort)
            let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
            do {
                try await client.startSession(targetPort: portRec, auth: auth)
                let getAETE = AppleEvent(
                    eventClass: AEConstants.classAppleScript,
                    eventID: AEConstants.eventGetAETE,
                    parameters: [AERecordField(keyword: AEConstants.keyDirectObject, value: .int32(Int32(language)))]
                )
                let reply = try await client.sendAppleEvent(getAETE, expectReply: true)
                await client.close()
                var dicts: [AETEDictionary] = []
                if let direct = reply?.parameter(for: AEConstants.keyDirectObject) {
                    if case .raw(let code, let data) = direct, code == AEConstants.typeAETE {
                        if let parsed = try? AETEDecoder.decode(data) { dicts.append(parsed) }
                    } else if case .list(let items) = direct {
                        for item in items {
                            if case .raw(let code, let data) = item, code == AEConstants.typeAETE,
                               let parsed = try? AETEDecoder.decode(data) {
                                dicts.append(parsed)
                            }
                        }
                    }
                }
                return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
            } catch {
                await client.close()
                throw error
            }
        }

        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x24)
        do {
            let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
            let dest = try await resolvePPCDestination(
                target: parsedTarget.object,
                zone: parsedTarget.zone,
                opened: opened,
                replySocket: 0x24
            )
            let ports = (try? await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)) ?? []
            let portRec = Self.matchPortRec(named: portName, from: ports)
            let conn = try await ADSPConnection.connect(
                to: dest,
                over: opened.io,
                localSocket: 0x25,
                closeIOOnTeardown: false
            )
            let session = try await PPCClient.startSession(over: conn, targetPort: portRec, auth: auth)
            let dicts = try await session.fetchDictionary(languageCode: language)
            await session.end()
            await conn.close()
            await opened.io.close()
            return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
        } catch {
            await opened.io.close()
            throw error
        }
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
        guard eventClass.utf8.count == 4, eventID.utf8.count == 4 else {
            throw AfterTalkMCPError.invalidArgument("'event_class' and 'event_id' must be 4-character codes (e.g. 'aevt'/'oapp').")
        }
        let auth = Self.resolvePPCAuth(credentials)
        var aeParams: [AERecordField] = []
        if let params = parameters {
            for (k, v) in params.sorted(by: { $0.key < $1.key }) where k.utf8.count == 4 {
                aeParams.append(AERecordField(keyword: AEFourCC(stringLiteral: k), value: Self.valueToAEDesc(v)))
            }
        }
        let event = AppleEvent(
            eventClass: AEFourCC(stringLiteral: eventClass),
            eventID: AEFourCC(stringLiteral: eventID),
            parameters: aeParams
        )

        return try await coordinator.withExclusiveAccess(for: "ppc:\(target)") {
            if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
                let portRec = try await EPPCClient.resolvePort(named: portName, host: eppcHost, port: eppcPort)
                let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
                do {
                    try await client.startSession(targetPort: portRec, auth: auth)
                    let reply = try await client.sendAppleEvent(event, expectReply: waitReply)
                    await client.close()
                    return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
                } catch {
                    await client.close()
                    throw error
                }
            }

            let tx = try await self.resolveAppleTalkTransport(transport)
            let opened = try await self.openDatagramIO(transport: tx, replySocket: 0x24)
            do {
                let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
                let dest = try await self.resolvePPCDestination(
                    target: parsedTarget.object,
                    zone: parsedTarget.zone,
                    opened: opened,
                    replySocket: 0x24
                )
                let ports = (try? await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)) ?? []
                let portRec = Self.matchPortRec(named: portName, from: ports)
                let conn = try await ADSPConnection.connect(
                    to: dest,
                    over: opened.io,
                    localSocket: 0x25,
                    closeIOOnTeardown: false
                )
                let session = try await PPCClient.startSession(over: conn, targetPort: portRec, auth: auth)
                let reply = try await session.sendAppleEvent(event, expectReply: waitReply)
                await session.end()
                await conn.close()
                await opened.io.close()
                return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
            } catch {
                await opened.io.close()
                throw error
            }
        }
    }

    // MARK: - PPC Helpers

    private static func resolvePPCAuth(_ ref: CredentialRef?) -> PPCAuth {
        guard let ref else { return .guest }
        let r = ref.resolve()
        if r.isGuest { return .guest }
        return .registeredUser(username: r.username ?? "", password: r.password ?? "")
    }

    private static func parseEPPCTarget(_ target: String, transport: TransportSpec?) -> (host: String, port: UInt16)? {
        if target.lowercased().hasPrefix("eppc://") {
            let trimmed = String(target.dropFirst(7))
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            let host = String(parts[0])
            let port = parts.count > 1 ? (UInt16(parts[1]) ?? PPCConstants.defaultEPPCPort) : PPCConstants.defaultEPPCPort
            return (host, port)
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
    private static func valueToAEDesc(_ val: Value) -> PPCToolbox.AEDesc {
        switch val {
        case .string(let s): return .text(s)
        case .int(let i): return .int32(Int32(clamping: i))
        case .bool(let b): return .boolean(b)
        case .array(let arr): return .list(arr.map { valueToAEDesc($0) })
        case .object(let dict):
            if let typeTag = dict["type"]?.stringValue,
               let rawVal = dict["value"]?.stringValue {
                switch typeTag.lowercased() {
                case "type":
                    if rawVal.utf8.count == 4 { return .type(AEFourCC(stringLiteral: rawVal)) }
                case "enum":
                    if rawVal.utf8.count == 4 { return .enumerated(AEFourCC(stringLiteral: rawVal)) }
                default:
                    if typeTag.utf8.count == 4, let decoded = Data(base64Encoded: rawVal) {
                        return .raw(type: AEFourCC(stringLiteral: typeTag), data: decoded)
                    }
                }
            }
            let fields = dict.sorted(by: { $0.key < $1.key })
                .filter { $0.key.utf8.count == 4 }
                .map { AERecordField(keyword: AEFourCC(stringLiteral: $0.key), value: valueToAEDesc($0.value)) }
            return .record(fields)
        default:
            return .text("\(val)")
        }
    }

    private static func encodeAppleEventReply(eventClass: String, eventID: String, reply: PPCToolbox.AppleEvent?) -> Value {
        guard let reply else {
            return .object(["event_class": .string(eventClass), "event_id": .string(eventID), "reply": .null])
        }
        let params: [String: Value] = Dictionary(uniqueKeysWithValues: reply.parameters.map {
            ($0.keyword.description, .string("\($0.value)"))
        })
        return .object([
            "event_class": .string(eventClass),
            "event_id": .string(eventID),
            "reply_class": .string(reply.eventClass.description),
            "reply_id": .string(reply.eventID.description),
            "parameters": .object(params),
        ])
    }
}
#endif
