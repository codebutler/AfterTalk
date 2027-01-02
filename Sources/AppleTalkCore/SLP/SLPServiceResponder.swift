// SLPServiceResponder.swift
// AppleTalkCore

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Extensible Service Registration & Pure SA Responder Engine

/// Extensible service entry advertised by an `SLPServiceAgent`.
///
/// Supports AFP over TCP (`service:afpovertcp` + legacy `afp` alias for Mac OS 8.5–9 Network Browser),
/// LPR virtual printing (`service:lpr`), and arbitrary future SLP service types.
public struct SLPServiceRegistration: Sendable, Equatable, Hashable, Identifiable {
    /// Unique registry identifier used for updates and unregistration.
    public var id: String
    /// Canonical advertised service type returned in `SrvTypeRply` (e.g. `"service:afpovertcp"`, `"service:lpr"`).
    public var serviceType: String
    /// Additional service type aliases that match incoming `SrvRqst` queries (e.g. `["afpovertcp", "service:afp", "afp"]`).
    public var serviceTypeAliases: [String]
    /// Primary service URL advertised for `serviceType` (e.g. `"service:afpovertcp://192.168.1.42/?NAME=AfterTalk"`).
    public var url: String
    /// Optional per-alias URL overrides keyed by canonical service type (e.g. `"afp"` → `"afp://192.168.1.42/?NAME=AfterTalk"`).
    public var aliasURLs: [String: String]
    /// Scopes in which this service is advertised (defaults to `["DEFAULT"]`, RFC 2608 §6).
    public var scopes: [String]
    /// Service attributes returned in `AttrRply` and evaluated against `SrvRqst` predicates.
    public var attributes: [SLPAttribute]
    /// Advertisement lifetime in seconds (RFC 2165 §4.4, RFC 2608 §4.3).
    public var lifetime: UInt16
    /// Naming authority (`""` for default IANA, RFC 2608 §10.1).
    public var namingAuthority: String

    public init(
        id: String? = nil,
        serviceType: String,
        serviceTypeAliases: [String] = [],
        url: String,
        aliasURLs: [String: String] = [:],
        scopes: [String] = [SLPConstants.defaultScope],
        attributes: [SLPAttribute] = [],
        lifetime: UInt16 = SLPConstants.defaultLifetime,
        namingAuthority: String = ""
    ) {
        self.id = id ?? "\(serviceType)|\(url)"
        self.serviceType = serviceType
        self.serviceTypeAliases = serviceTypeAliases
        self.url = url
        self.aliasURLs = aliasURLs
        self.scopes = scopes.isEmpty ? [SLPConstants.defaultScope] : scopes
        self.attributes = attributes
        self.lifetime = lifetime
        self.namingAuthority = namingAuthority
    }

    /// Build a standard AFP-over-TCP registration compatible with Mac OS 8.5–9 Network Browser,
    /// Mac OS X 10.0–10.1 NSL/SLP, Netatalk 2.x, and RFC 2608 `service:afpovertcp` UAs.
    ///
    /// Queries for `service:afpovertcp` / `afpovertcp` receive `service:afpovertcp://<host>[:<port>]/?NAME=<name>`,
    /// while legacy Mac OS 8.5–9 / NSL queries for `afp` / `service:afp` receive `afp://<host>[:<port>]/?NAME=<name>`.
    public static func afpOverTCP(
        name: String,
        host: String,
        port: UInt16 = SLPConstants.defaultAFPPort,
        scopes: [String] = [SLPConstants.defaultScope],
        lifetime: UInt16 = SLPConstants.defaultLifetime
    ) -> SLPServiceRegistration {
        let primaryURL = SLPServiceURL.afpOverTCPURL(host: host, port: port, name: name, legacyScheme: false)
        let legacyURL = SLPServiceURL.afpOverTCPURL(host: host, port: port, name: name, legacyScheme: true)
        let attrs: [SLPAttribute] = [
            SLPAttribute(tag: "NAME", value: name),
            SLPAttribute(tag: "server-name", value: name),
            SLPAttribute(tag: "port", value: "\(port)"),
        ]
        return SLPServiceRegistration(
            id: "afpovertcp|\(host):\(port)|\(name)",
            serviceType: SLPConstants.afpOverTCPServiceType,
            serviceTypeAliases: ["afpovertcp", "service:afp", "afp"],
            url: primaryURL,
            aliasURLs: ["afp": legacyURL],
            scopes: scopes,
            attributes: attrs,
            lifetime: lifetime
        )
    }

    /// Build a standard RFC 2609 LPR printer registration (`service:lpr://<host>[:<port>]/<queue>`).
    public static func lpr(
        name: String,
        host: String,
        port: UInt16 = SLPConstants.defaultLPRPort,
        queue: String = "lp",
        scopes: [String] = [SLPConstants.defaultScope],
        lifetime: UInt16 = SLPConstants.defaultLifetime
    ) -> SLPServiceRegistration {
        let url = SLPServiceURL.lprURL(host: host, port: port, queue: queue)
        let attrs: [SLPAttribute] = [
            SLPAttribute(tag: "NAME", value: name),
            SLPAttribute(tag: "printer-name", value: name),
            SLPAttribute(tag: "queue", value: queue),
        ]
        return SLPServiceRegistration(
            id: "lpr|\(host):\(port)|\(queue)",
            serviceType: SLPConstants.lprServiceType,
            serviceTypeAliases: ["lpr", "service:printer:lpr", "printer:lpr"],
            url: url,
            scopes: scopes,
            attributes: attrs,
            lifetime: lifetime
        )
    }

    /// Return the URL to advertise for a queried service type, or `nil` if this registration does not match.
    public func matchingURL(forQueriedServiceType queried: String) -> String? {
        let key = SLPMatcher.canonicalServiceTypeKey(queried)
        guard !key.isEmpty else { return nil }
        if SLPMatcher.canonicalServiceTypeKey(serviceType) == key {
            return url
        }
        for alias in serviceTypeAliases {
            if SLPMatcher.canonicalServiceTypeKey(alias) == key {
                return aliasURLs[key] ?? url
            }
        }
        return nil
    }

    /// Return true if an `AttrRqst` target matches this registration's primary URL, an alias URL,
    /// its service type, or (for AFP-over-TCP only, where clients may omit `?NAME=`) the same
    /// `(concreteType, host, port)` endpoint. Non-AFP services (such as `service:lpr://host/queue1`
    /// vs `/queue2`) preserve their URL resource path when comparing endpoints.
    public func matchesAttrTarget(_ urlOrType: String) -> Bool {
        let normTarget = SLPMatcher.normalize(urlOrType)
        if SLPMatcher.normalize(url) == normTarget {
            return true
        }
        if aliasURLs.values.contains(where: { SLPMatcher.normalize($0) == normTarget }) {
            return true
        }
        if let reqURL = SLPServiceURL.parse(urlOrType),
           let reqHost = reqURL.host,
           let regURL = SLPServiceURL.parse(url),
           let regHost = regURL.host {
            let sameEndpoint = reqHost.lowercased() == regHost.lowercased()
                && reqURL.port == regURL.port
                && matchingURL(forQueriedServiceType: reqURL.serviceType) != nil
            if sameEndpoint {
                // Path-insensitive fallback is restricted to AFP-over-TCP (which carries server name in `?NAME=`).
                // Services like LPR distinguish distinct resources by path (`/queue1` vs `/queue2`).
                if reqURL.isAFPOverTCP && regURL.isAFPOverTCP {
                    return true
                }
                if SLPMatcher.normalize(reqURL.path ?? "") == SLPMatcher.normalize(regURL.path ?? "") {
                    return true
                }
            }
        }
        return matchingURL(forQueriedServiceType: urlOrType) != nil
    }

    /// All distinct SLPv1 service type strings (canonical, stripped concrete, and aliases) whose
    /// RFC 2165 §3.6.2 hash-derived multicast groups an SA should join for this registration.
    public var v1MulticastServiceTypeNames: [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = raw.trimmingWhitespace()
            guard !trimmed.isEmpty else { return }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
            let stripped = SLPMatcher.canonicalServiceTypeKey(trimmed)
            if !stripped.isEmpty && seen.insert(stripped).inserted {
                result.append(stripped)
            }
        }
        add(serviceType)
        for alias in serviceTypeAliases {
            add(alias)
        }
        return result
    }
}

/// Pure, deterministic SLPv1 & SLPv2 Service Agent request-to-reply state machine (WASI-safe).
///
/// Enforces RFC 2165 and RFC 2608 responder rules:
/// - **PRList suppression (RFC 2165 §21.2, RFC 2608 §6.3):** silently drops requests listing any local IPv4 address.
/// - **Multicast silence (RFC 2165 §5.1, RFC 2608 §6.1, §7, §8.2, §11.1):** never emits empty replies or error
///   packets in response to multicast/broadcast queries.
/// - **Unicast error reporting (RFC 2608 §7):** returns `PARSE_ERROR` or `SCOPE_NOT_SUPPORTED` for invalid unicast requests.
/// - **SLPv2 SA discovery (RFC 2608 §8.6):** replies to `SrvRqst("service:service-agent")` with `SAAdvert`.
public enum SLPServiceResponder {

    /// Evaluate an incoming decoded SLP request and return the reply `SLPPacket` to unicast back,
    /// or `nil` if the request must be silently ignored.
    public static func handleRequest(
        _ packet: SLPPacket,
        registrations: [SLPServiceRegistration],
        localAddresses: Set<String> = [],
        receivedViaMulticast: Bool = false
    ) -> SLPPacket? {
        // SLPv2 carries REQUEST_MCAST in header flags; SLPv1 relies on socket destination detection.
        let isMulticast = receivedViaMulticast || packet.isMulticast
        let normalizedLocal = Set(localAddresses.map { $0.trimmingWhitespace().lowercased() })

        // RFC 2608 §6.3 / RFC 2165 §21.2: SA MUST NOT reply if any of its addresses is already in PRList.
        func suppressedByPRList(_ prList: [String]) -> Bool {
            prList.contains { normalizedLocal.contains($0.trimmingWhitespace().lowercased()) }
        }

        switch packet.body {
        case .srvRqst(let req) where !suppressedByPRList(req.prList):
            return answerServiceRequest(
                req, packet, registrations: registrations, localAddresses: localAddresses, isMulticast: isMulticast
            )
        case .srvTypeRqst(let req) where !suppressedByPRList(req.prList):
            return answerServiceTypeRequest(req, packet, registrations: registrations, isMulticast: isMulticast)
        case .attrRqst(let req) where !suppressedByPRList(req.prList):
            return answerAttributeRequest(req, packet, registrations: registrations, isMulticast: isMulticast)
        default:
            return nil
        }
    }

    /// Lists the addresses of the services of one type (RFC 2608 §8.1, RFC 2165 §5).
    private static func answerServiceRequest(
        _ req: SLPSrvRqst,
        _ packet: SLPPacket,
        registrations: [SLPServiceRegistration],
        localAddresses: Set<String>,
        isMulticast: Bool
    ) -> SLPPacket? {
        let queriedKey = SLPMatcher.canonicalServiceTypeKey(req.serviceType)
        if queriedKey.isEmpty {
            // RFC 2608 §8.1: Empty service type is a PARSE_ERROR (unicast only).
            return isMulticast ? nil : errorReply(for: packet, code: .parseError)
        }

        // RFC 2608 §8.6: Service Agent Discovery (`SrvRqst` for `"service:service-agent"` → `SAAdvert`).
        if packet.version == .v2 && queriedKey == "service-agent" {
            return advertiseServiceAgent(
                to: packet, scopes: req.scopes, registrations: registrations, localAddresses: localAddresses
            )
        }

        // RFC 2608 §8.1 & §11.1: Empty scope list is forbidden on regular SLPv2 requests.
        if packet.version == .v2 && req.scopes.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }

        var matchedEntries: [SLPURLEntry] = []
        var anyScopeMatched = false
        for reg in registrations {
            guard SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version) else {
                continue
            }
            anyScopeMatched = true
            guard let matchedURL = reg.matchingURL(forQueriedServiceType: req.serviceType) else {
                continue
            }
            guard SLPMatcher.predicateMatches(req.predicate, attributes: reg.attributes, version: packet.version) else {
                continue
            }
            matchedEntries.append(SLPURLEntry(lifetime: reg.lifetime, url: matchedURL))
        }

        if !anyScopeMatched && !registrations.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }
        if matchedEntries.isEmpty && isMulticast {
            // RFC 2608 §8.2 & RFC 2165 §5.1: MUST NOT send an empty SrvRply to a multicast request.
            return nil
        }
        return SLPPacket(
            version: packet.version,
            xid: packet.xid,
            languageTag: packet.languageTag,
            charEncoding: packet.charEncoding,
            body: .srvRply(SLPSrvRply(errorCode: SLPErrorCode.ok.rawValue, entries: matchedEntries))
        )
    }

    /// Says which scopes and service types this computer has (RFC 2608 §8.6).
    private static func advertiseServiceAgent(
        to packet: SLPPacket,
        scopes: [String],
        registrations: [SLPServiceRegistration],
        localAddresses: Set<String>
    ) -> SLPPacket? {
        guard !registrations.isEmpty else { return nil }
        let saScopes = uniqueScopes(from: registrations)
        // RFC 2608 §8.6 & §11.2 explicitly permit an empty scope list for SA discovery.
        if !scopes.isEmpty && !SLPMatcher.scopeMatches(requested: scopes, registered: saScopes, version: .v2) {
            return nil
        }
        let saHost = localAddresses.sorted().first ?? "127.0.0.1"
        let types = uniqueServiceTypes(from: registrations)
        let attrs = types.isEmpty ? [] : [SLPAttribute(tag: "service-type", values: types)]
        return SLPPacket(
            version: .v2,
            xid: packet.xid,
            languageTag: packet.languageTag,
            body: .saAdvert(SLPSAAdvert(
                url: "\(SLPConstants.serviceAgentServiceType)://\(saHost)",
                scopes: saScopes,
                attributes: attrs
            ))
        )
    }

    /// Lists the types of services there are (RFC 2608 §10.1, RFC 2165 §7).
    private static func answerServiceTypeRequest(
        _ req: SLPSrvTypeRqst, _ packet: SLPPacket, registrations: [SLPServiceRegistration], isMulticast: Bool
    ) -> SLPPacket? {
        if packet.version == .v2 && req.scopes.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }

        var matchedTypes: [String] = []
        var seen = Set<String>()
        var anyScopeMatched = false
        for reg in registrations {
            guard SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version) else {
                continue
            }
            anyScopeMatched = true
            guard namingAuthorityMatches(req.namingAuthority, serviceNA: reg.namingAuthority) else {
                continue
            }
            // RFC 2608 §10.2 & RFC 2165 §8: append `.na` suffix only for non-IANA naming authorities.
            let formattedType: String
            if reg.namingAuthority.isEmpty {
                formattedType = reg.serviceType
            } else {
                formattedType = "\(reg.serviceType).\(reg.namingAuthority)"
            }
            let key = formattedType.lowercased()
            if seen.insert(key).inserted {
                matchedTypes.append(formattedType)
            }
        }

        if !anyScopeMatched && !registrations.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }
        if matchedTypes.isEmpty && isMulticast {
            return nil
        }
        return SLPPacket(
            version: packet.version,
            xid: packet.xid,
            languageTag: packet.languageTag,
            charEncoding: packet.charEncoding,
            body: .srvTypeRply(SLPSrvTypeRply(errorCode: SLPErrorCode.ok.rawValue, serviceTypes: matchedTypes))
        )
    }

    /// Gives the attributes of one service or of all services of a type (RFC 2608 §10.3, RFC 2165 §12).
    private static func answerAttributeRequest(
        _ req: SLPAttrRqst, _ packet: SLPPacket, registrations: [SLPServiceRegistration], isMulticast: Bool
    ) -> SLPPacket? {
        if packet.version == .v2 && req.scopes.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }

        let isFullURL = slpFindSubstring(in: req.urlOrServiceType, of: ":/") != nil
        var collected: [SLPAttribute] = []
        var anyScopeMatched = false
        var anyTargetMatched = false

        for reg in registrations {
            // RFC 2165 §12: Scope in SLPv1 AttrRqst is ignored if a full service URL is provided.
            let scopeOK = (packet.version == .v1 && isFullURL)
                || SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version)
            guard scopeOK else { continue }
            anyScopeMatched = true
            guard reg.matchesAttrTarget(req.urlOrServiceType) else { continue }
            anyTargetMatched = true
            let filtered = SLPAttributeCodec.filter(reg.attributes, matchingTags: req.tags)
            for attr in filtered where !collected.contains(attr) {
                collected.append(attr)
            }
        }

        if !anyScopeMatched && !registrations.isEmpty {
            return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
        }
        if (!anyTargetMatched || collected.isEmpty) && isMulticast {
            return nil
        }
        return SLPPacket(
            version: packet.version,
            xid: packet.xid,
            languageTag: packet.languageTag,
            charEncoding: packet.charEncoding,
            body: .attrRply(SLPAttrRply(errorCode: SLPErrorCode.ok.rawValue, attributes: collected))
        )
    }

    /// Construct a matching unicast error reply preserving version, XID, language tag, and charset (RFC 2608 §7).
    private static func errorReply(for request: SLPPacket, code: SLPErrorCode) -> SLPPacket? {
        let replyBody: SLPMessageBody
        switch request.body {
        case .srvRqst:
            replyBody = .srvRply(SLPSrvRply(errorCode: code.rawValue, entries: []))
        case .srvTypeRqst:
            replyBody = .srvTypeRply(SLPSrvTypeRply(errorCode: code.rawValue, serviceTypes: []))
        case .attrRqst:
            replyBody = .attrRply(SLPAttrRply(errorCode: code.rawValue, attributes: []))
        default:
            return nil
        }
        return SLPPacket(
            version: request.version,
            xid: request.xid,
            languageTag: request.languageTag,
            charEncoding: request.charEncoding,
            body: replyBody
        )
    }

    private static func namingAuthorityMatches(_ requested: SLPNamingAuthority, serviceNA: String) -> Bool {
        switch requested {
        case .all:
            return true
        case .iana:
            return serviceNA.isEmpty || serviceNA.lowercased() == "iana"
        case .named(let na):
            return SLPMatcher.normalize(na) == SLPMatcher.normalize(serviceNA)
        }
    }

    private static func uniqueScopes(from registrations: [SLPServiceRegistration]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for reg in registrations {
            for s in reg.scopes {
                let norm = SLPMatcher.normalize(s)
                if !norm.isEmpty && seen.insert(norm).inserted {
                    result.append(s)
                }
            }
        }
        return result.isEmpty ? [SLPConstants.defaultScope] : result
    }

    private static func uniqueServiceTypes(from registrations: [SLPServiceRegistration]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for reg in registrations {
            let key = reg.serviceType.lowercased()
            if seen.insert(key).inserted {
                result.append(reg.serviceType)
            }
        }
        return result
    }
}
