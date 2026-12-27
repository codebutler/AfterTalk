// StandaloneMCPBackend+Printing.swift
// AfterTalkMCP
//
// Classic AppleTalk printing client (`print_printers`, `print_send`) across all 5
// classic printer families (LaserWriter, ImageWriter II, ImageWriter LQ, HP DeskWriter,
// and Color StyleWriter / GrayShare ADSP), plus CUPS printer listing.

#if !os(WASI)
import Foundation
public import MCP
import AppleTalkCore
import PAPProtocol

extension StandaloneMCPBackend {

    // MARK: - Printing Client (`print_printers`, `print_send`)

    public func queryPrinters(
        printer: String?,
        transport: TransportSpec?,
        zone: String?,
        printerTypes: [String]?,
        queryStatus: Bool
    ) async throws -> Value {
        let tx = try resolveAppleTalkTransport(transport)
        let replySocket: UInt8 = 0x22
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        let effectiveZone = zone ?? "*"

        // Resolve requested printer types to canonical + alias NBP types, defaulting to all 5 classic printer families.
        let nbpTypes: [String]
        if let requested = printerTypes, !requested.isEmpty {
            var resolvedTypes: [String] = []
            for token in requested {
                if let parsed = ClassicPrinterType.from(cliToken: token) {
                    for t in parsed.allNBPTypes where !resolvedTypes.contains(t) {
                        resolvedTypes.append(t)
                    }
                } else if !resolvedTypes.contains(token) {
                    resolvedTypes.append(token)
                }
            }
            nbpTypes = resolvedTypes.isEmpty ? ClassicPrinterType.allSupportedNBPTypes : resolvedTypes
        } else {
            nbpTypes = ClassicPrinterType.allSupportedNBPTypes
        }

        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let client = PAPClient(io: opened.io, localSocket: replySocket)

            if let target = printer, !target.isEmpty {
                let resolved = try await PAPPrinterResolver.resolve(
                    target: target,
                    zone: effectiveZone,
                    nbpTypes: nbpTypes,
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )
                let family = ClassicPrinterType.from(nbpType: resolved.nbpType)
                let status: String?
                if queryStatus && family?.transport != .adspGrayShare {
                    status = try? await client.getStatus(at: resolved.address)
                } else {
                    status = nil
                }
                await opened.io.close()
                return .object([
                    "printer": .object([
                        "name": .string(resolved.name),
                        "type": .string(resolved.nbpType),
                        "family": family.map { .string($0.rawValue) } ?? .null,
                        "transport": .string(family?.transport.rawValue ?? "pap"),
                        "zone": .string(resolved.zone),
                        "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                        "status": status.map { .string($0) } ?? .null,
                    ])
                ])
            }

            var results: [Value] = []
            var seenKeys = Set<String>()
            for pType in nbpTypes {
                let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router,
                    object: "=",
                    type: pType,
                    zone: effectiveZone,
                    timeout: .seconds(3),
                    retryInterval: .seconds(1)
                )
                for tuple in tuples {
                    let dedupKey = "\(tuple.object)|\(tuple.type)|\(tuple.network).\(tuple.node).\(tuple.socket)"
                    guard seenKeys.insert(dedupKey).inserted else { continue }
                    let sls = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    let family = ClassicPrinterType.from(nbpType: tuple.type)
                    let status: String?
                    if queryStatus && family?.transport != .adspGrayShare {
                        status = try? await client.getStatus(at: sls)
                    } else {
                        status = nil
                    }
                    results.append(.object([
                        "name": .string(tuple.object),
                        "type": .string(tuple.type),
                        "family": family.map { .string($0.rawValue) } ?? .null,
                        "transport": .string(family?.transport.rawValue ?? "pap"),
                        "zone": .string(tuple.zone),
                        "address": .string("\(sls.network).\(sls.node).\(sls.socket)"),
                        "status": status.map { .string($0) } ?? .null,
                    ]))
                }
            }
            await opened.io.close()
            let cupsPrinters = await PrintOutputBackend.listCUPSPrintersAsync()
            return .object([
                "count": .int(results.count),
                "printers": .array(results),
                "cups_printers": .array(cupsPrinters.map { .string($0) }),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func sendPrintJob(
        printer: String,
        localPath: String?,
        textContent: String?,
        postscriptContent: String?,
        printerType: String?,
        transport: TransportSpec?,
        zone: String?,
        color: Bool
    ) async throws -> Value {
        let targetFamily = printerType.flatMap { ClassicPrinterType.from(cliToken: $0) } ?? .laserWriter

        let payload: Data
        if let ps = postscriptContent {
            payload = Data(ps.utf8)
        } else if let txt = textContent {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-\(UUID().uuidString).txt")
            try Data(txt.utf8).write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            payload = try await PrintOutputBackend.prepareJobAsync(from: tmp, for: targetFamily, colorMode: color)
        } else if let path = localPath {
            let expanded = MCPPathNormalizer.expandLocalPath(path)
            payload = try await PrintOutputBackend.prepareJobAsync(from: URL(fileURLWithPath: expanded), for: targetFamily, colorMode: color)
        } else {
            throw AfterTalkMCPError.invalidArgument("Provide 'local_path', 'text_content', or 'postscript_content'.")
        }

        let tx = try resolveAppleTalkTransport(transport)
        let replySocket: UInt8 = 0x22
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        let nbpTypes = printerType != nil ? targetFamily.allNBPTypes : ClassicPrinterType.allSupportedNBPTypes

        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let resolved = try await PAPPrinterResolver.resolve(
                target: printer,
                zone: zone ?? "*",
                nbpTypes: nbpTypes,
                io: opened.io,
                localAddress: localAddr,
                replySocket: replySocket,
                router: discovery.router
            )
            let client = PAPClient(io: opened.io, localSocket: replySocket)
            try await client.sendJob(payload, to: resolved.address)
            await opened.io.close()
            return .object([
                "printer": .string(resolved.name),
                "printer_type": .string(targetFamily.rawValue),
                "color": .bool(color),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "bytes_sent": .int(payload.count),
                "completed": .bool(true),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }
}
#endif
import AFPSession
