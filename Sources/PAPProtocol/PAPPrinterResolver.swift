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
    /// Nothing has a name at this address, so nothing says what kind of printer it is.
    case unknownType(address: String, zone: String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let target, let zone):
            return "No AppleTalk printer matching '\(target)' found in zone '\(zone)'."
        case .unknownType(let address, let zone):
            return "No AppleTalk printer is registered at \(address) in zone '\(zone)', so its type is unknown. Give the printer type, its name or its zone."
        }
    }
}

/// Shared resolver for AppleTalk PAP printer names (`object`, `object:type@zone`)
/// and explicit `net.node.socket` addresses.
public enum PAPPrinterResolver {
    /// Resolves either an explicit `net.node.socket` AppleTalk address or an NBP
    /// printer name across the given `nbpTypes` (defaulting to `LaserWriter`).
    ///
    /// An address doesn't tell what the printer understands. Unless all `nbpTypes` are names for the same kind of
    /// printer, this looks up what is registered there.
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
            let name = "\(addr.network).\(addr.node).\(addr.socket)"
            let families = Set(nbpTypes.map(ClassicPrinterType.from(nbpType:)))
            // SC 880 commands address the share by its NBP object even when the
            // user supplied a socket (§4.7 of docs/reverse-engineering/05-printers.md).
            if families.count <= 1 && !families.contains(.epsonShared) {
                return ResolvedPAPPrinter(
                    name: name, nbpType: nbpTypes.first ?? PAPConstants.nbpType, zone: zone, address: addr
                )
            }
            let registered = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io, localAddress: localAddress, replySocket: replySocket, router: router,
                object: "=", type: "=", zone: zone, timeout: .seconds(3), retryInterval: .seconds(1)
            ).filter { entity in
                guard entity.node == addr.node, entity.socket == addr.socket else { return false }
                if entity.network == addr.network { return true }
                // A zero network addresses this cable. Accept its actual number or a
                // non-routable startup number, never a remote node with the same ID
                // (Inside AppleTalk, 2nd ed., pp. 4-7–4-9, and CableMembers.contains).
                guard addr.network == 0 else { return false }
                return entity.network == localAddress.network
                    || router?.networkRange.contains(entity.network) == true
                    || (0xFF00...0xFFFE).contains(entity.network)
            }
            // A socket can have several names (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4). A printer's comes first.
            // Only the kinds that were asked for count, under any name that such a printer uses.
            guard let match = registered.first(where: { entity in
                nbpTypes.contains { AppleTalkNameCodec.equalsCaseInsensitive($0, entity.type) }
            }) ?? registered.first(where: { entity in
                ClassicPrinterType.from(nbpType: entity.type).map { families.contains($0) } ?? false
            }) else {
                throw PAPPrinterResolutionError.unknownType(address: name, zone: zone)
            }
            let resolved = AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
            return ResolvedPAPPrinter(name: match.object, nbpType: match.type, zone: match.zone, address: resolved)
        }

        let parsed = NBPNameParser.parse(target, defaultType: nbpTypes.first ?? PAPConstants.nbpType)
        let effectiveZone = parsed.zone == "*" ? zone : parsed.zone
        let typesToTry: [String]
        if target.contains(":") {
            typesToTry = [parsed.type]
        } else {
            typesToTry = nbpTypes.isEmpty ? [PAPConstants.nbpType] : nbpTypes
        }

        let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            router: router,
            object: parsed.object,
            types: typesToTry,
            zone: effectiveZone,
            timeout: .seconds(3),
            retryInterval: .seconds(1),
            // A full name belongs to one printer (Ch. 7, p. 7-6), so there is nothing more to wait for.
            stopsAtFirstMatch: !parsed.object.contains { $0 == "=" || $0 == "\u{2248}" }
        )
        // One printer can have its name under several types. The one that was asked for first counts.
        let match = typesToTry.lazy.compactMap { type in
            tuples.first { NBPNameMatcher.matches(type, $0.type) }
        }.first
        guard let match else { throw PAPPrinterResolutionError.notFound(target: target, zone: effectiveZone) }
        return ResolvedPAPPrinter(
            name: match.object,
            nbpType: match.type,
            zone: match.zone,
            address: AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
        )
    }
}
#endif
