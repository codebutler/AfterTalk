// PAPPrinterResolver.swift
// PAPProtocol
//
// Shared NBP / AppleTalk address printer target resolution used by both
// AfterTalkCLI (`aft print`) and AfterTalkMCP (`print_printers`, `print_send`).
//
// Authoritative specifications:
// - Inside AppleTalk, Second Edition (1990), Chapter 7 "Name Binding Protocol"
//   & Chapter 10 "Printer Access Protocol" (pp. 10-4 to 10-12).

#if !os(WASI)
public import Foundation
public import AppleTalkCore

/// Resolved AppleTalk printer identity and PAP Server Listening Socket (SLS).
public struct ResolvedPAPPrinter: Equatable, Sendable {
    /// Printer NBP object name (or formatted `net.node.socket` if addressed directly).
    public let name: String
    /// Resolved NBP type (e.g. `"LaserWriter"`, `"ImageWriter"`, `"LQ"`, `"DeskWriter"`).
    public let nbpType: String
    /// Resolved AppleTalk zone.
    public let zone: String
    /// PAP Server Listening Socket (SLS) AppleTalk address.
    public let address: AppleTalkAddress

    public init(name: String, nbpType: String, zone: String, address: AppleTalkAddress) {
        self.name = name
        self.nbpType = nbpType
        self.zone = zone
        self.address = address
    }
}

/// Errors thrown when resolving an AppleTalk printer target.
public enum PAPPrinterResolutionError: Error, LocalizedError, Sendable {
    case notFound(target: String, zone: String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let target, let zone):
            return "No AppleTalk printer matching '\(target)' found in zone '\(zone)'."
        }
    }
}

/// Shared resolver for AppleTalk PAP printer names (`object`, `object:type@zone`)
/// and explicit `net.node.socket` addresses.
public enum PAPPrinterResolver {
    /// Resolves either an explicit `net.node.socket` AppleTalk address or an NBP
    /// printer name across the given `nbpTypes` (defaulting to `LaserWriter`).
    public static func resolve(
        target: String,
        zone: String = "*",
        nbpTypes: [String] = [PAPConstants.nbpType],
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?
    ) async throws -> ResolvedPAPPrinter {
        if let addr = try? AddressParser.parseAddress(target) {
            return ResolvedPAPPrinter(
                name: "\(addr.network).\(addr.node).\(addr.socket)",
                nbpType: nbpTypes.first ?? PAPConstants.nbpType,
                zone: zone,
                address: addr
            )
        }

        let parsed = NBPNameParser.parse(target, defaultType: nbpTypes.first ?? PAPConstants.nbpType)
        let effectiveZone = parsed.zone == "*" ? zone : parsed.zone
        let typesToTry: [String]
        if target.contains(":") {
            typesToTry = [parsed.type]
        } else {
            typesToTry = nbpTypes.isEmpty ? [PAPConstants.nbpType] : nbpTypes
        }

        for nbpType in typesToTry {
            let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: router,
                object: parsed.object,
                type: nbpType,
                zone: effectiveZone,
                timeout: .seconds(3),
                retryInterval: .seconds(1),
                // A full name belongs to one printer (Ch. 7, p. 7-6), so there is nothing more to wait for.
                stopsAtFirstMatch: !parsed.object.contains { $0 == "=" || $0 == "\u{2248}" }
            )
            if let match = tuples.first {
                return ResolvedPAPPrinter(
                    name: match.object,
                    nbpType: match.type,
                    zone: match.zone,
                    address: AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
                )
            }
        }

        throw PAPPrinterResolutionError.notFound(target: target, zone: effectiveZone)
    }
}
#endif
