// SLPTests.swift
// AppleTalkCoreTests
//
// Comprehensive unit and round-trip tests for SLPv1 (RFC 2165) and SLPv2 (RFC 2608):
// wire encoding/decoding, exact header & URL entry layouts, URL parsing/formatting,
// scope & predicate matching, PRList & multicast silence rules, extensible registry
// (AFP + LPR), and SA <-> UA round-trips (in-process bus + live loopback UDP).

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("SLP (Service Location Protocol v1 & v2) Tests")
struct SLPTests {

    // MARK: - SLPv1 (RFC 2165) Wire Encoding & Decoding

    @Test("SLPv1 SrvRqst wire layout matches RFC 2165 §4 & §5 (12-byte header + single predicate)")
    func slpV1SrvRqstWireFormat() throws {
        let req = SLPSrvRqst(
            prList: ["192.168.1.10"],
            serviceType: "afpovertcp",
            scopes: ["DEFAULT"],
            predicate: "(NAME==Mac9)"
        )
        let pkt = SLPPacket(
            version: .v1,
            xid: 0x1234,
            languageTag: "en",
            charEncoding: SLPConstants.charsetUTF8,
            body: .srvRqst(req)
        )

        let wire = try SLPCodec.encode(pkt)

        // RFC 2165 §4: 12-byte fixed header
        #expect(wire[0] == 0x01) // Version = 1
        #expect(wire[1] == 0x01) // Function = SrvReq (1)
        let declaredLen = (Int(wire[2]) << 8) | Int(wire[3])
        #expect(declaredLen == wire.count)
        #expect(wire[4] == 0x00) // Flags
        #expect(wire[5] == 0x00) // Dialect = 0
        #expect(wire[6] == UInt8(ascii: "e"))
        #expect(wire[7] == UInt8(ascii: "n"))
        let charset = (UInt16(wire[8]) << 8) | UInt16(wire[9])
        #expect(charset == SLPConstants.charsetUTF8)
        let xid = (UInt16(wire[10]) << 8) | UInt16(wire[11])
        #expect(xid == 0x1234)

        // Decode round-trip
        let decoded = try SLPCodec.decode(wire)
        #expect(decoded.version == .v1)
        #expect(decoded.xid == 0x1234)
        #expect(decoded.languageTag == "en")
        #expect(decoded.charEncoding == SLPConstants.charsetUTF8)
        if case .srvRqst(let d) = decoded.body {
            #expect(d.prList == ["192.168.1.10"])
            #expect(d.serviceType == "afpovertcp")
            #expect(d.scopes == ["DEFAULT"])
            #expect(d.predicate == "(NAME==Mac9)")
        } else {
            Issue.record("Expected .srvRqst body")
        }
    }

    @Test("SLPv1 SrvRply wire layout matches RFC 2165 §4.2 & §6 (no reserved byte, no auth count)")
    func slpV1SrvRplyWireFormat() throws {
        let entry = SLPURLEntry(lifetime: 3600, url: "service:afpovertcp://192.168.1.42/?NAME=Mac9")
        let pkt = SLPPacket(
            version: .v1,
            xid: 0x00AB,
            body: .srvRply(SLPSrvRply(errorCode: 0, entries: [entry]))
        )

        let wire = try SLPCodec.encode(pkt)

        // Header(12) + errCode(2) + count(2) + lifetime(2) + urlLen(2) + urlBytes
        let expectedLen = 12 + 2 + 2 + 2 + 2 + entry.url.utf8.count
        #expect(wire.count == expectedLen)
        #expect(wire[1] == SLPFunction.srvRply.rawValue)
        // Byte 12..13 = errorCode (0), 14..15 = count (1), 16..17 = lifetime (3600)
        let lifetime = (UInt16(wire[16]) << 8) | UInt16(wire[17])
        #expect(lifetime == 3600)
        let urlLen = (UInt16(wire[18]) << 8) | UInt16(wire[19])
        #expect(Int(urlLen) == entry.url.utf8.count)

        let decoded = try SLPCodec.decode(wire)
        #expect(decoded == pkt)
    }

    @Test("SLPv1 SrvTypeRqst & SrvTypeRply wire layout matches RFC 2165 §7 & §8 (item count, not byte length)")
    func slpV1SrvTypeRoundTrip() throws {
        for na in [SLPNamingAuthority.iana, .all, .named("apple")] {
            let rqst = SLPPacket(
                version: .v1,
                xid: 0x0042,
                body: .srvTypeRqst(SLPSrvTypeRqst(namingAuthority: na, scopes: ["DEFAULT"]))
            )
            let rqstWire = try SLPCodec.encode(rqst)
            let decodedRqst = try SLPCodec.decode(rqstWire)
            #expect(decodedRqst == rqst)
        }

        let rply = SLPPacket(
            version: .v1,
            xid: 0x0042,
            body: .srvTypeRply(SLPSrvTypeRply(errorCode: 0, serviceTypes: ["service:afpovertcp", "service:lpr"]))
        )
        let rplyWire = try SLPCodec.encode(rply)
        // Byte 14..15 must be item count (2), NOT byte length!
        let itemCount = (UInt16(rplyWire[14]) << 8) | UInt16(rplyWire[15])
        #expect(itemCount == 2)

        let decodedRply = try SLPCodec.decode(rplyWire)
        #expect(decodedRply == rply)
    }

    @Test("SLPv1 AttrRqst & AttrRply encode/decode with escaping and MacRoman charset")
    func slpV1AttrRoundTrip() throws {
        let req = SLPPacket(
            version: .v1,
            xid: 0x0701,
            charEncoding: SLPConstants.charsetMacRoman,
            body: .attrRqst(SLPAttrRqst(
                urlOrServiceType: "service:afpovertcp://192.168.1.42",
                scopes: ["DEFAULT"],
                tags: ["NAME", "port"]
            ))
        )
        let reqWire = try SLPCodec.encode(req)
        #expect(try SLPCodec.decode(reqWire) == req)

        let rply = SLPPacket(
            version: .v1,
            xid: 0x0701,
            body: .attrRply(SLPAttrRply(attributes: [
                SLPAttribute(tag: "NAME", value: "Quadra (800), Lab"),
                SLPAttribute(tag: "port", value: "548"),
            ]))
        )
        let rplyWire = try SLPCodec.encode(rply)
        let decodedRply = try SLPCodec.decode(rplyWire)
        #expect(decodedRply == rply)
    }

    // MARK: - SLPv2 (RFC 2608) Wire Encoding & Decoding

    @Test("SLPv2 SrvRqst wire layout matches RFC 2608 §8 & §8.1 (14B + langTag, 24-bit length, 16-bit flags)")
    func slpV2SrvRqstWireFormat() throws {
        let req = SLPSrvRqst(
            prList: ["192.168.1.2", "192.168.1.3"],
            serviceType: "service:afpovertcp",
            scopes: ["DEFAULT"],
            predicate: "(NAME=AfterTalk)",
            spi: ""
        )
        let pkt = SLPPacket(
            version: .v2,
            xid: 0xCAFE,
            languageTag: "en",
            isMulticast: true,
            body: .srvRqst(req)
        )

        let wire = try SLPCodec.encode(pkt)

        #expect(wire[0] == 0x02) // Version = 2
        #expect(wire[1] == 0x01) // Function = SrvRqst (1)
        let len24 = (Int(wire[2]) << 16) | (Int(wire[3]) << 8) | Int(wire[4])
        #expect(len24 == wire.count)
        let flags16 = (UInt16(wire[5]) << 8) | UInt16(wire[6])
        #expect(flags16 == SLPv2Flags.requestMulticast.rawValue) // 0x2000
        let nextExt = (Int(wire[7]) << 16) | (Int(wire[8]) << 8) | Int(wire[9])
        #expect(nextExt == 0)
        let xid = (UInt16(wire[10]) << 8) | UInt16(wire[11])
        #expect(xid == 0xCAFE)
        let langLen = (UInt16(wire[12]) << 8) | UInt16(wire[13])
        #expect(langLen == 2)
        #expect(wire[14] == UInt8(ascii: "e"))
        #expect(wire[15] == UInt8(ascii: "n"))

        let decoded = try SLPCodec.decode(wire)
        #expect(decoded == pkt)
    }

    @Test("SLPv2 SrvRply wire layout matches RFC 2608 §4.3 & §8.2 (1B reserved + lifetime + url + 1B authCount)")
    func slpV2SrvRplyWireFormat() throws {
        let entry = SLPURLEntry(lifetime: 10800, url: "service:afpovertcp://10.0.1.5/?NAME=AfterTalk")
        let pkt = SLPPacket(
            version: .v2,
            xid: 0x5678,
            languageTag: "en",
            body: .srvRply(SLPSrvRply(errorCode: 0, entries: [entry]))
        )

        let wire = try SLPCodec.encode(pkt)

        // Header(14 + 2 = 16) + errCode(2) + count(2) + reserved(1) + lifetime(2) + urlLen(2) + url + numAuths(1)
        let expectedLen = 16 + 2 + 2 + 1 + 2 + 2 + entry.url.utf8.count + 1
        #expect(wire.count == expectedLen)
        #expect(wire[20] == 0x00) // 1-byte Reserved field BEFORE lifetime!
        let lifetime = (UInt16(wire[21]) << 8) | UInt16(wire[22])
        #expect(lifetime == 10800)
        #expect(wire.last == 0x00) // numUrlAuths = 0

        let decoded = try SLPCodec.decode(wire)
        #expect(decoded == pkt)
    }

    @Test("SLPv2 SrvTypeRqst, SrvTypeRply, AttrRqst, AttrRply, and SAAdvert round-trip")
    func slpV2AllMessagesRoundTrip() throws {
        let srvTypeRqst = SLPPacket(
            version: .v2,
            xid: 10,
            isMulticast: true,
            body: .srvTypeRqst(SLPSrvTypeRqst(namingAuthority: .all, scopes: ["DEFAULT"]))
        )
        #expect(try SLPCodec.decode(try SLPCodec.encode(srvTypeRqst)) == srvTypeRqst)

        let srvTypeRply = SLPPacket(
            version: .v2,
            xid: 10,
            body: .srvTypeRply(SLPSrvTypeRply(errorCode: 0, serviceTypes: ["service:afpovertcp", "service:lpr"]))
        )
        let stWire = try SLPCodec.encode(srvTypeRply)
        // Byte 18..19 must be byte length of "service:afpovertcp,service:lpr" (30 bytes), NOT item count!
        let listByteLen = (UInt16(stWire[18]) << 8) | UInt16(stWire[19])
        #expect(listByteLen == UInt16("service:afpovertcp,service:lpr".utf8.count))
        #expect(try SLPCodec.decode(stWire) == srvTypeRply)

        let attrRqst = SLPPacket(
            version: .v2,
            xid: 11,
            body: .attrRqst(SLPAttrRqst(
                urlOrServiceType: "service:afpovertcp://192.168.1.42",
                scopes: ["DEFAULT"],
                tags: ["NAME", "server-*"]
            ))
        )
        #expect(try SLPCodec.decode(try SLPCodec.encode(attrRqst)) == attrRqst)

        let attrRply = SLPPacket(
            version: .v2,
            xid: 11,
            body: .attrRply(SLPAttrRply(attributes: [
                SLPAttribute(tag: "NAME", value: "Eric's Mac (Lab)"),
                SLPAttribute(tag: "tags", values: ["a=b", "c,d"]),
                SLPAttribute(keyword: "afp22"),
            ]))
        )
        #expect(try SLPCodec.decode(try SLPCodec.encode(attrRply)) == attrRply)

        let saAdvert = SLPPacket(
            version: .v2,
            xid: 12,
            body: .saAdvert(SLPSAAdvert(
                url: "service:service-agent://192.168.1.42",
                scopes: ["DEFAULT"],
                attributes: [SLPAttribute(tag: "service-type", values: ["service:afpovertcp", "service:lpr"])]
            ))
        )
        #expect(try SLPCodec.decode(try SLPCodec.encode(saAdvert)) == saAdvert)
    }

    @Test("SLPCodec rejects malformed, truncated, or unsupported version packets")
    func codecErrorHandling() {
        #expect(throws: SLPCodecError.self) {
            _ = try SLPCodec.decode(Data([0x02]))
        }
        #expect(throws: SLPCodecError.unsupportedVersion(3)) {
            _ = try SLPCodec.decode(Data(repeating: 0x03, count: 16))
        }
        #expect(throws: SLPCodecError.self) {
            // Valid v2 header prefix claiming 100 bytes when only 16 bytes exist
            _ = try SLPCodec.decode(Data([0x02, 0x01, 0x00, 0x00, 0x64, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0x65, 0x6E]))
        }
    }

    // MARK: - URL Parsing & Formatting

    @Test("SLPServiceURL parses service:afpovertcp://, legacy afp://, AppleTalk :/at/, and service:lpr://")
    func urlParsingAndFormatting() throws {
        // 1. Canonical service:afpovertcp:// with default port 548 + ?NAME=
        let url1 = try #require(SLPServiceURL.parse("service:afpovertcp://192.168.1.42/?NAME=PowerMac%20G4"))
        #expect(url1.isAFPOverTCP)
        #expect(!url1.isAppleTalk)
        #expect(url1.host == "192.168.1.42")
        #expect(url1.port == 548)
        #expect(url1.name == "PowerMac G4")

        // 2. Custom port
        let url2 = try #require(SLPServiceURL.parse("service:afpovertcp://files.local:10548/?NAME=Custom%20AFP"))
        #expect(url2.isAFPOverTCP)
        #expect(url2.host == "files.local")
        #expect(url2.port == 10548)
        #expect(url2.name == "Custom AFP")

        // 3. Netatalk / Mac OS 9 legacy afp:// with NAME & ZONE
        let url3 = try #require(SLPServiceURL.parse("afp://10.0.0.5/?NAME=Mac%20OS%209&ZONE=Engineering"))
        #expect(url3.isAFPOverTCP)
        #expect(url3.host == "10.0.0.5")
        #expect(url3.port == 548)
        #expect(url3.name == "Mac OS 9")
        #expect(url3.zone == "Engineering")

        // 4. MacRoman percent-encoded fallback (0x8E = 'é' in MacRoman)
        let url4 = try #require(SLPServiceURL.parse("afp://10.0.0.6/?NAME=Caf%8E"))
        #expect(url4.name == "Café")

        // 5. AppleTalk transport URL (service:afpovertcp:/at/...) — parsed cleanly, not marked TCP
        let url5 = try #require(SLPServiceURL.parse("service:afpovertcp:/at/Quadra%20800:Engineering"))
        #expect(url5.isAppleTalk)
        #expect(!url5.isAFPOverTCP)
        #expect(url5.host == nil)
        #expect(url5.name == "Quadra 800")
        #expect(url5.zone == "Engineering")

        // 6. LPR printer URL
        let url6 = try #require(SLPServiceURL.parse("service:lpr://192.168.1.20/LaserWriter"))
        #expect(!url6.isAFPOverTCP)
        #expect(url6.concreteType == "lpr")
        #expect(url6.host == "192.168.1.20")
        #expect(url6.port == 515)
        #expect(url6.path == "LaserWriter")

        // 7. Formatters round-trip cleanly
        let formattedAFP = SLPServiceURL.afpOverTCPURL(host: "192.168.1.42", port: 548, name: "Eric's Mac")
        #expect(formattedAFP == "service:afpovertcp://192.168.1.42/?NAME=Eric%27s%20Mac")
        let reparsed = try #require(SLPServiceURL.parse(formattedAFP))
        #expect(reparsed.name == "Eric's Mac")
        #expect(reparsed.host == "192.168.1.42")
        #expect(reparsed.port == 548)

        let formattedLPR = SLPServiceURL.lprURL(host: "192.168.1.42", port: 515, queue: "AfterTalk")
        #expect(formattedLPR == "service:lpr://192.168.1.42/AfterTalk")
    }

    // MARK: - Scope & Predicate Matching

    @Test("Scope matching enforces RFC 2165 & RFC 2608 rules including case-insensitivity and v1 unscoped interop")
    func scopeAndPredicateMatching() {
        // Case-insensitive & whitespace folding
        #expect(SLPMatcher.scopeMatches(requested: ["default"], registered: ["DEFAULT"], version: .v2))
        #expect(SLPMatcher.scopeMatches(requested: ["  Lab   One "], registered: ["lab one"], version: .v2))
        #expect(!SLPMatcher.scopeMatches(requested: ["OTHER"], registered: ["DEFAULT"], version: .v2))

        // SLPv2 forbids empty scope list on regular requests
        #expect(!SLPMatcher.scopeMatches(requested: [], registered: ["DEFAULT"], version: .v2))

        // SLPv1 unscoped request matches DEFAULT (RFC 2608 App. A) and unscoped registrations
        #expect(SLPMatcher.scopeMatches(requested: [], registered: ["DEFAULT"], version: .v1))
        #expect(SLPMatcher.scopeMatches(requested: ["DEFAULT"], registered: ["DEFAULT"], version: .v1))
        #expect(!SLPMatcher.scopeMatches(requested: ["OTHER"], registered: ["DEFAULT"], version: .v1))

        // Predicates (RFC 2254 §4 / RFC 2608 §8.1 LDAPv3 filters & RFC 2165 §5.4 SLPv1 where clauses)
        let attrs = [
            SLPAttribute(tag: "NAME", value: "AfterTalk Server"),
            SLPAttribute(tag: "port", value: "548"),
            SLPAttribute(keyword: "afp22"),
        ]
        #expect(SLPMatcher.predicateMatches("", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(NAME=AfterTalk*)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(NAME=*)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(afp22)", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(missing=*)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(&(NAME=*Server)(port=548))", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(&(NAME=*Server)(port=999))", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(|(port=999)(port=548))", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(!(port=999))", attributes: attrs))
        // Numeric comparison operators (<=, >=, <, >, !=, ~=)
        #expect(SLPMatcher.predicateMatches("(port<=548)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(port>=548)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(port<600)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(port>500)", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(port<548)", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(port>548)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(port!=999)", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(port!=548)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(NAME~=aftertalk*)", attributes: attrs))
        // RFC 2165 §5.4 top-level comma-separated query-join & nested boolean AST
        #expect(SLPMatcher.predicateMatches("(NAME==AfterTalk*),(port==548)", attributes: attrs))
        #expect(!SLPMatcher.predicateMatches("(NAME==AfterTalk*),(port==999)", attributes: attrs))
        #expect(SLPMatcher.predicateMatches("(&(|(port<=548)(port>=1000))(!(NAME=Other)))", attributes: attrs))
        // Malformed predicates safely evaluate to false instead of crashing
        #expect(!SLPMatcher.predicateMatches("(&(NAME=AfterTalk)", attributes: attrs))
    }

    // MARK: - Service Agent Responder Protocol Rules

    @Test("SLPServiceResponder enforces PRList suppression, multicast silence, alias URLs, and SAAdvert")
    func responderProtocolRules() throws {
        let afpReg = SLPServiceRegistration.afpOverTCP(name: "AfterTalk", host: "192.168.1.42", port: 548)
        let lprReg = SLPServiceRegistration.lpr(name: "LaserWriter", host: "192.168.1.42", queue: "lw")
        let regs = [afpReg, lprReg]
        let localIPs: Set<String> = ["192.168.1.42"]

        // 1. PRList containing SA's own IP suppresses reply completely
        let suppressedReq = SLPPacket(
            version: .v2,
            xid: 1,
            isMulticast: true,
            body: .srvRqst(SLPSrvRqst(prList: ["192.168.1.42"], serviceType: "service:afpovertcp"))
        )
        #expect(SLPServiceResponder.handleRequest(suppressedReq, registrations: regs, localAddresses: localIPs, receivedViaMulticast: true) == nil)

        // 2. Multicast query for unknown type produces NO reply (silence rule)
        let unknownMcast = SLPPacket(
            version: .v2,
            xid: 2,
            isMulticast: true,
            body: .srvRqst(SLPSrvRqst(serviceType: "service:unknown"))
        )
        #expect(SLPServiceResponder.handleRequest(unknownMcast, registrations: regs, localAddresses: localIPs, receivedViaMulticast: true) == nil)

        // 3. Unicast query for wrong scope returns SCOPE_NOT_SUPPORTED
        let badScopeUnicast = SLPPacket(
            version: .v2,
            xid: 3,
            isMulticast: false,
            body: .srvRqst(SLPSrvRqst(serviceType: "service:afpovertcp", scopes: ["OTHER"]))
        )
        let errReply = try #require(SLPServiceResponder.handleRequest(badScopeUnicast, registrations: regs, localAddresses: localIPs, receivedViaMulticast: false))
        if case .srvRply(let r) = errReply.body {
            #expect(r.errorCode == SLPErrorCode.scopeNotSupported.rawValue)
            #expect(r.entries.isEmpty)
        } else {
            Issue.record("Expected SrvRply error")
        }

        // 4. Querying `afp` alias returns `afp://...`, while `service:afpovertcp` returns `service:afpovertcp://...`
        let afpLegacyReq = SLPPacket(version: .v1, xid: 4, body: .srvRqst(SLPSrvRqst(serviceType: "afp", scopes: [])))
        let afpLegacyReply = try #require(SLPServiceResponder.handleRequest(afpLegacyReq, registrations: regs, localAddresses: localIPs, receivedViaMulticast: true))
        if case .srvRply(let r) = afpLegacyReply.body {
            #expect(r.entries.first?.url == "afp://192.168.1.42/?NAME=AfterTalk")
        } else {
            Issue.record("Expected SrvRply for legacy afp query")
        }

        // 5. SLPv2 SA discovery (`service:service-agent`) returns SAAdvert with both registered types
        let saReq = SLPPacket(version: .v2, xid: 5, isMulticast: true, body: .srvRqst(SLPSrvRqst(serviceType: "service:service-agent", scopes: [])))
        let saReply = try #require(SLPServiceResponder.handleRequest(saReq, registrations: regs, localAddresses: localIPs, receivedViaMulticast: true))
        if case .saAdvert(let advert) = saReply.body {
            #expect(advert.url == "service:service-agent://192.168.1.42")
            #expect(advert.scopes == ["DEFAULT"])
            let svcTypes = advert.attributes.first(where: { $0.tag == "service-type" })?.values ?? []
            #expect(svcTypes.contains("service:afpovertcp"))
            #expect(svcTypes.contains("service:lpr"))
        } else {
            Issue.record("Expected SAAdvert reply")
        }
    }

    // MARK: - Deterministic Bus SA <-> UA Round-Trip (SLPv1 & SLPv2)

    @Test("SA <-> UA round-trip over SLPPacketBus discovers AFP & LPR via both SLPv1 and SLPv2")
    func busRoundTripV1AndV2() async throws {
        let bus = SLPPacketBus()
        let sa = SLPServiceAgent(
            port: SLPConstants.port,
            localAddresses: ["192.168.1.42"],
            bus: bus
        )
        await sa.register(SLPServiceRegistration.afpOverTCP(name: "Quadra 840AV", host: "192.168.1.42", port: 548))
        await sa.register(SLPServiceRegistration.lpr(name: "LaserWriter IIg", host: "192.168.1.42", queue: "lw"))
        try await sa.start()
        defer { Task { await sa.stop() } }

        let ua = SLPUserAgent(targetPort: SLPConstants.port, bus: bus)

        // 1. SLPv1-only AFP discovery (224.0.1.22:427)
        let v1Servers = try await ua.discoverAFPServers(
            versions: [.v1],
            timeout: .milliseconds(350),
            retries: 1
        )
        #expect(v1Servers.count == 1)
        #expect(v1Servers.first?.name == "Quadra 840AV")
        #expect(v1Servers.first?.host == "192.168.1.42")
        #expect(v1Servers.first?.port == 548)
        #expect(v1Servers.first?.slpVersion == .v1)

        // 2. SLPv2-only AFP discovery (239.255.255.253:427)
        let v2Servers = try await ua.discoverAFPServers(
            versions: [.v2],
            timeout: .milliseconds(350),
            retries: 1
        )
        #expect(v2Servers.count == 1)
        #expect(v2Servers.first?.name == "Quadra 840AV")
        #expect(v2Servers.first?.slpVersion == .v2)

        // 3. Combined SLPv1 + SLPv2 deduplicates cleanly to 1 server preferring SLPv2
        let combined = try await ua.discoverAFPServers(
            versions: [.v2, .v1],
            timeout: .milliseconds(350),
            retries: 2
        )
        #expect(combined.count == 1)
        #expect(combined.first?.slpVersion == .v2)

        // 4. SrvTypeRqst discovers both AFP and LPR
        let typesV2 = try await ua.discoverServiceTypes(versions: [.v2], timeout: .milliseconds(350))
        #expect(typesV2.contains("service:afpovertcp"))
        #expect(typesV2.contains("service:lpr"))

        let typesV1 = try await ua.discoverServiceTypes(versions: [.v1], timeout: .milliseconds(350))
        #expect(typesV1.contains("service:afpovertcp"))
        #expect(typesV1.contains("service:lpr"))

        // 5. AttrRqst fetches attributes by URL
        let attrs = try await ua.queryAttributes(
            urlOrServiceType: "service:afpovertcp://192.168.1.42",
            from: "192.168.1.42",
            version: .v2,
            timeout: .milliseconds(1500)
        )
        #expect(attrs.first(where: { $0.tag == "NAME" })?.firstValue == "Quadra 840AV")
        #expect(attrs.first(where: { $0.tag == "port" })?.firstValue == "548")
    }

    @Test("UA resolves missing server name via AttrRqst when SrvRply URL omits ?NAME=")
    func busMissingNameFetchedViaAttrRqst() async throws {
        let bus = SLPPacketBus()
        let sa = SLPServiceAgent(
            port: SLPConstants.port,
            localAddresses: ["10.0.0.9"],
            bus: bus
        )
        await sa.register(SLPServiceRegistration(
            serviceType: SLPConstants.afpOverTCPServiceType,
            url: "service:afpovertcp://10.0.0.9",
            attributes: [SLPAttribute(tag: "NAME", value: "PowerMac 9600")]
        ))
        try await sa.start()
        defer { Task { await sa.stop() } }

        let ua = SLPUserAgent(targetPort: SLPConstants.port, bus: bus)
        let servers = try await ua.discoverAFPServers(
            versions: [.v2],
            timeout: .milliseconds(350),
            retries: 1,
            fetchMissingNames: true
        )
        #expect(servers.count == 1)
        #expect(servers.first?.name == "PowerMac 9600")
        #expect(servers.first?.host == "10.0.0.9")
    }

    @Test("Servers that never tell their name do not hold up the search", .timeLimit(.minutes(1)))
    func namesAreAskedForWithinTheTimeout() async throws {
        let bus = SLPPacketBus()
        let agent = SLPServiceAgent(port: SLPConstants.port, localAddresses: ["10.0.0.9"], bus: bus)
        for number in 0..<30 {
            // No attributes, so the agent has no name to give.
            await agent.register(SLPServiceRegistration(
                serviceType: SLPConstants.afpOverTCPServiceType, url: "service:afpovertcp://10.0.1.\(number)", attributes: []
            ))
        }
        try await agent.start()
        defer { Task { await agent.stop() } }
        let started = ContinuousClock.now
        let servers = try await SLPUserAgent(targetPort: SLPConstants.port, bus: bus).discoverAFPServers(
            versions: [.v2], timeout: .milliseconds(400), retries: 1, fetchMissingNames: true
        )
        #expect(servers.count == 30)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    // MARK: - Live Loopback UDP Round-Trip (Ephemeral Port)

    @Test("Live UDP loopback SA <-> UA round-trip on ephemeral port handles SLPv1 & SLPv2")
    func liveLoopbackUDPRoundTrip() async throws {
        let sa = SLPServiceAgent(
            port: 0, // ephemeral port, requires no privileges
            localAddresses: ["127.0.0.1"]
        )
        await sa.register(SLPServiceRegistration.afpOverTCP(name: "Loopback Mac", host: "127.0.0.1", port: 10548))
        try await sa.start()
        defer { Task { await sa.stop() } }

        let boundPort = await sa.boundPort
        #expect(boundPort > 0)

        let ua = SLPUserAgent(targetPort: boundPort, unicastHost: "127.0.0.1")

        let discoveredV2 = try await ua.discoverAFPServers(
            versions: [.v2],
            timeout: .milliseconds(2500),
            retries: 2
        )
        #expect(discoveredV2.count == 1)
        #expect(discoveredV2.first?.name == "Loopback Mac")
        #expect(discoveredV2.first?.host == "127.0.0.1")
        #expect(discoveredV2.first?.port == 10548)

        let discoveredV1 = try await ua.discoverAFPServers(
            versions: [.v1],
            timeout: .milliseconds(2500),
            retries: 2
        )
        #expect(discoveredV1.count == 1)
        #expect(discoveredV1.first?.name == "Loopback Mac")
        #expect(discoveredV1.first?.slpVersion == .v1)

        let attrs = try await ua.queryAttributes(
            urlOrServiceType: "service:afpovertcp",
            from: "127.0.0.1",
            port: boundPort,
            version: .v2,
            timeout: .seconds(5)
        )
        #expect(attrs.first(where: { $0.tag == "NAME" })?.firstValue == "Loopback Mac")
    }

    @Test("Live loopback multicast-mode UA (unicastHost == nil) discovers local SA across SLPv2, SLPv1, and SrvTypeRqst")
    func liveLoopbackMulticastModeDiscoversLocalSA() async throws {
        // Mirrors `aft talk discover --slp` against a same-host `SLPServiceAgent` on macOS/Linux:
        // `unicastHost` is `nil` (multicast mode), so discovery exercises `lo0` multicast membership,
        // `IP_MULTICAST_LOOP`, `SO_REUSEPORT`, and the `127.0.0.1` unicast fallback when macOS
        // Application Firewall blocks `en0` inbound UDP on unsigned local binaries.
        let sa = SLPServiceAgent(
            port: 0,
            localAddresses: ["127.0.0.1"]
        )
        await sa.register(SLPServiceRegistration.afpOverTCP(
            name: "Localhost AFP Server",
            host: "127.0.0.1",
            port: 10548
        ))
        await sa.register(SLPServiceRegistration.lpr(
            name: "Localhost LaserWriter",
            host: "127.0.0.1",
            queue: "lp"
        ))
        try await sa.start()
        defer { Task { await sa.stop() } }

        let boundPort = await sa.boundPort
        #expect(boundPort > 0)

        // Default multicast-mode User Agent (unicastHost == nil), targeting the SA's ephemeral port.
        let ua = SLPUserAgent(targetPort: boundPort)

        let discoveredV2 = try await ua.discoverAFPServers(
            versions: [.v2],
            timeout: .milliseconds(2500),
            retries: 2
        )
        #expect(discoveredV2.count == 1)
        #expect(discoveredV2.first?.name == "Localhost AFP Server")
        #expect(discoveredV2.first?.host == "127.0.0.1")
        #expect(discoveredV2.first?.port == 10548)
        #expect(discoveredV2.first?.slpVersion == .v2)

        let discoveredV1 = try await ua.discoverAFPServers(
            versions: [.v1],
            timeout: .milliseconds(2500),
            retries: 2
        )
        #expect(discoveredV1.count == 1)
        #expect(discoveredV1.first?.name == "Localhost AFP Server")
        #expect(discoveredV1.first?.slpVersion == .v1)

        let combined = try await ua.discoverAFPServers(
            versions: [.v2, .v1],
            timeout: .milliseconds(2500),
            retries: 2
        )
        #expect(combined.count == 1)
        #expect(combined.first?.slpVersion == .v2)

        let serviceTypes = try await ua.discoverServiceTypes(
            versions: [.v2, .v1],
            timeout: .milliseconds(2500)
        )
        #expect(serviceTypes.contains("service:afpovertcp"))
        #expect(serviceTypes.contains("service:lpr"))
    }

    @Test("SLPServiceAgent.startGracefully() returns false without crashing on invalid bind configuration")
    func gracefulFallbackDoesNotThrow() async {
        // Invalid multicast group address triggers open() failure and exercises graceful fallback path
        let sa = SLPServiceAgent(
            port: 0,
            v1MulticastGroup: "not-an-ip",
            v2MulticastGroup: "239.255.255.253"
        )
        let started = await sa.startGracefully()
        #expect(!started)
        #expect(await sa.isRunning == false)
        #expect(await sa.lastStartError != nil)
    }

    // MARK: - Regression Tests (Copilot Review Fixes)

    @Test("Non-ASCII UTF-8 attributes (Café) round-trip losslessly in both SLPv1 and SLPv2")
    func nonASCIIUTF8AttributeRoundTrip() throws {
        let attrs = [
            SLPAttribute(tag: "NAME", value: "Café (Lab), naïve"),
            SLPAttribute(tag: "location", value: "München=Büro"),
        ]
        for version in [SLPVersion.v1, SLPVersion.v2] {
            let formatted = SLPAttributeCodec.format(attrs, version: version)
            #expect(formatted.contains("Café"))
            #expect(!formatted.contains("Ã©"))
            let parsed = SLPAttributeCodec.parse(formatted, version: version)
            #expect(parsed == attrs)

            let rply = SLPPacket(
                version: version,
                xid: 0x0404,
                charEncoding: SLPConstants.charsetUTF8,
                body: .attrRply(SLPAttrRply(attributes: attrs))
            )
            let decoded = try SLPCodec.decode(try SLPCodec.encode(rply))
            #expect(decoded == rply)
        }
    }

    @Test("Predicates honor version-specific unescaping (SLPv1 &#40; vs SLPv2 \\XX) and distinguish escaped literal * from wildcard")
    func versionSpecificPredicateUnescapingAndEscapedAsterisk() {
        let parenAttrs = [SLPAttribute(tag: "NAME", value: "Quadra(800)")]
        // SLPv1 uses RFC 2165 §17.1.1 decimal HTML entities
        #expect(SLPMatcher.predicateMatches("(NAME==Quadra&#40;800&#41;)", attributes: parenAttrs, version: .v1))
        #expect(!SLPMatcher.predicateMatches("(NAME==Quadra&#40;900&#41;)", attributes: parenAttrs, version: .v1))
        // SLPv2 uses RFC 2608 §6.4 \XX hex escapes
        #expect(SLPMatcher.predicateMatches("(NAME=Quadra\\28800\\29)", attributes: parenAttrs, version: .v2))

        // Escaped literal `*` (\2A in v2, &#42; in v1) must NOT act as a wildcard
        let serverAttrs = [SLPAttribute(tag: "NAME", value: "AfterTalk Server")]
        let literalStarAttrs = [SLPAttribute(tag: "NAME", value: "AfterTalk*")]

        #expect(SLPMatcher.predicateMatches("(NAME=AfterTalk*)", attributes: serverAttrs, version: .v2))
        #expect(!SLPMatcher.predicateMatches("(NAME=AfterTalk\\2A)", attributes: serverAttrs, version: .v2))
        #expect(SLPMatcher.predicateMatches("(NAME=AfterTalk\\2A)", attributes: literalStarAttrs, version: .v2))

        #expect(!SLPMatcher.predicateMatches("(NAME==AfterTalk&#42;)", attributes: serverAttrs, version: .v1))
        #expect(SLPMatcher.predicateMatches("(NAME==AfterTalk&#42;)", attributes: literalStarAttrs, version: .v1))

        // Escaped single `*` (`\2A`) is literal equality, NOT attribute presence (`(NAME=*)`)
        #expect(SLPMatcher.predicateMatches("(NAME=*)", attributes: serverAttrs, version: .v2))
        #expect(!SLPMatcher.predicateMatches("(NAME=\\2A)", attributes: serverAttrs, version: .v2))
    }

    @Test("Multiple LPR queues on the same host preserve distinct URL paths in AttrRqst and UA discovery")
    func lprMultiQueuePathSeparation() async throws {
        let q1 = SLPServiceRegistration.lpr(name: "LaserWriter Color", host: "192.168.1.20", queue: "queue1")
        let q2 = SLPServiceRegistration.lpr(name: "LaserWriter Mono", host: "192.168.1.20", queue: "queue2")

        // Responder AttrRqst for /queue1 must NOT merge /queue2's attributes
        let attrReq = SLPPacket(
            version: .v2,
            xid: 0x1111,
            body: .attrRqst(SLPAttrRqst(urlOrServiceType: "service:lpr://192.168.1.20/queue1"))
        )
        let attrReply = try #require(SLPServiceResponder.handleRequest(attrReq, registrations: [q1, q2]))
        if case .attrRply(let r) = attrReply.body {
            let names = r.attributes.filter { $0.tag == "NAME" }.compactMap(\.firstValue)
            #expect(names == ["LaserWriter Color"])
            let queues = r.attributes.filter { $0.tag == "queue" }.compactMap(\.firstValue)
            #expect(queues == ["queue1"])
        } else {
            Issue.record("Expected AttrRply for LPR queue1")
        }

        // UA discovery for service:lpr must return BOTH queues without collapsing them into host:515
        let bus = SLPPacketBus()
        let sa = SLPServiceAgent(port: SLPConstants.port, localAddresses: ["192.168.1.20"], bus: bus)
        await sa.register(q1)
        await sa.register(q2)
        try await sa.start()
        defer { Task { await sa.stop() } }

        let ua = SLPUserAgent(targetPort: SLPConstants.port, bus: bus)
        let discovered = try await ua.discover(
            serviceTypes: [SLPConstants.lprServiceType],
            versions: [.v2],
            timeout: .milliseconds(350),
            retries: 1
        )
        #expect(discovered.count == 2)
        #expect(Set(discovered.map(\.url)) == Set([q1.url, q2.url]))
    }

    @Test("Per-query PRList isolation ensures an AFP reply never suppresses retries for LPR on the same SA")
    func perQueryPRListIsolation() async throws {
        let bus = SLPPacketBus()
        let saHost = "192.168.1.77"
        let saEndpoint = SLPBusEndpoint(host: saHost, port: SLPConstants.port)
        let afpReg = SLPServiceRegistration.afpOverTCP(name: "Dual Mac", host: saHost, port: 548)
        let lprReg = SLPServiceRegistration.lpr(name: "Dual Printer", host: saHost, queue: "lp")

        // Custom simulated SA: answers AFP immediately, drops the FIRST LPR attempt, and answers LPR on attempt 2.
        // Because SLPServiceResponder drops any request whose PRList includes saHost, LPR is ONLY recovered
        // if AFP's reply did not pollute LPR's PRList!
        let tracker = AttemptTracker()
        let subID = await bus.subscribe(
            endpoint: saEndpoint,
            multicastGroups: [SLPConstants.v2MulticastAddress]
        ) { dgram in
            guard let pkt = try? SLPCodec.decode(dgram.data),
                  case .srvRqst(let req) = pkt.body else { return }
            let key = SLPMatcher.canonicalServiceTypeKey(req.serviceType)
            let attemptNum = tracker.record(serviceKey: key, xid: pkt.xid, prList: req.prList)
            if key == "lpr" && attemptNum == 1 {
                return // Simulate dropped first LPR reply
            }
            if let reply = SLPServiceResponder.handleRequest(
                pkt,
                registrations: [afpReg, lprReg],
                localAddresses: [saHost],
                receivedViaMulticast: dgram.isMulticast
            ), let wire = try? SLPCodec.encode(reply) {
                await bus.send(SLPBusDatagram(
                    data: wire,
                    source: saEndpoint,
                    destination: dgram.source,
                    isMulticast: false
                ))
            }
        }
        defer { Task { await bus.unsubscribe(subID) } }

        let ua = SLPUserAgent(targetPort: SLPConstants.port, bus: bus)
        let discovered = try await ua.discover(
            serviceTypes: [SLPConstants.afpOverTCPServiceType, SLPConstants.lprServiceType],
            versions: [.v2],
            timeout: .milliseconds(400),
            retries: 2
        )

        #expect(discovered.count == 2)
        #expect(discovered.contains { $0.url == afpReg.url })
        #expect(discovered.contains { $0.url == lprReg.url })
        // Verify AFP retry included saHost in PRList (suppression) while LPR retry had empty PRList & stable XID!
        let snapshot = tracker.snapshot()
        try #require(snapshot.afpXIDs.count == 2)
        try #require(snapshot.lprXIDs.count == 2)
        #expect(snapshot.afpXIDs[0] == snapshot.afpXIDs[1])
        #expect(snapshot.lprXIDs[0] == snapshot.lprXIDs[1])
        #expect(snapshot.afpSecondPRList.contains(saHost))
        #expect(!snapshot.lprSecondPRList.contains(saHost))
    }

    @Test("RFC 2165 §3.6.2 service-specific multicast groups are derived by SLPhash and dynamically joined by SA")
    func v1ServiceSpecificMulticastGroups() async throws {
        let afpGroup = try #require(SLPCodec.v1ServiceSpecificMulticastAddress(for: "afpovertcp"))
        let expectedOffset = UInt32(SLPCodec.v1ServiceHash("afpovertcp"))
        #expect(expectedOffset < 1024)
        // Base 224.0.1.35 == 0xE0000123; derived IP must equal base + offset
        let parts = afpGroup.split(separator: ".").compactMap { UInt32($0) }
        #expect(parts.count == 4)
        let derivedIP = (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
        #expect(derivedIP == 0xE000_0123 + expectedOffset)

        // Verify dynamic join on SLPPacketBus: start SA BEFORE registering, then register AFP,
        // and send an SLPv1 SrvRqst specifically to `afpGroup` (NOT 224.0.1.22)!
        let bus = SLPPacketBus()
        let sa = SLPServiceAgent(port: SLPConstants.port, localAddresses: ["192.168.1.90"], bus: bus)
        try await sa.start()
        defer { Task { await sa.stop() } }

        let afpReg = SLPServiceRegistration.afpOverTCP(name: "Classic 8.6", host: "192.168.1.90", port: 548)
        await sa.register(afpReg)
        let groups = await sa.desiredMulticastGroups()
        #expect(groups.contains(SLPConstants.v1MulticastAddress))
        #expect(groups.contains(SLPConstants.v2MulticastAddress))
        #expect(groups.contains(afpGroup))

        // UA targeting the service-specific v1 multicast group discovers the server!
        let ua = SLPUserAgent(
            targetPort: SLPConstants.port,
            v1MulticastGroup: afpGroup,
            bus: bus
        )
        let found = try await ua.discover(
            serviceTypes: ["afpovertcp"],
            scopes: [],
            versions: [.v1],
            timeout: .milliseconds(350),
            retries: 1
        )
        #expect(found.count == 1)
        #expect(found.first?.name == "Classic 8.6")
    }

    @Test("UDP MTU packing caps oversized replies at 1400 bytes on complete entry boundaries and sets OVERFLOW")
    func udpMTUOverflowPacking() throws {
        var entries: [SLPURLEntry] = []
        for i in 1...40 {
            entries.append(SLPURLEntry(
                lifetime: 3600,
                url: "service:afpovertcp://192.168.1.\(i)/?NAME=Macintosh%20Server%20Number%20\(i)"
            ))
        }

        for version in [SLPVersion.v1, SLPVersion.v2] {
            let reply = SLPPacket(
                version: version,
                xid: 0x2222,
                body: .srvRply(SLPSrvRply(errorCode: 0, entries: entries))
            )
            let fullWire = try SLPCodec.encode(reply)
            #expect(fullWire.count > SLPConstants.defaultMTU)

            let udpWire = try SLPCodec.encodeForUDP(reply, maxBytes: SLPConstants.defaultMTU)
            #expect(udpWire.count <= SLPConstants.defaultMTU)

            let decoded = try SLPCodec.decode(udpWire)
            #expect(decoded.isOverflow == true)
            if case .srvRply(let r) = decoded.body {
                #expect(!r.entries.isEmpty)
                #expect(r.entries.count < entries.count)
                // Every included entry must be an intact, uncorrupted prefix entry
                #expect(r.entries == Array(entries.prefix(r.entries.count)))
            } else {
                Issue.record("Expected SrvRply after MTU packing")
            }
        }
    }

    @Test("SLPv1 SrvRqst sends empty scope [] (RFC 2165) instead of 'DEFAULT', while SLPv2 sends ['DEFAULT']")
    func slpV1DefaultScopeUsesEmptyScope() async throws {
        // Direct unit check on wireScopes helper
        #expect(SLPUserAgent.wireScopes(for: .v1, scopes: ["DEFAULT"]) == [])
        #expect(SLPUserAgent.wireScopes(for: .v1, scopes: ["default"]) == [])
        #expect(SLPUserAgent.wireScopes(for: .v1, scopes: ["LAB"]) == ["LAB"])
        #expect(SLPUserAgent.wireScopes(for: .v2, scopes: ["DEFAULT"]) == ["DEFAULT"])

        // End-to-end wire capture on SLPPacketBus: inspect actual SrvRqst bytes transmitted by SLPUserAgent
        let bus = SLPPacketBus()
        let capture = CapturedSrvRqstBox()
        let saEndpoint = SLPBusEndpoint(host: "192.168.1.55", port: SLPConstants.port)
        let subID = await bus.subscribe(
            endpoint: saEndpoint,
            multicastGroups: [SLPConstants.v1MulticastAddress, SLPConstants.v2MulticastAddress]
        ) { dgram in
            if let pkt = try? SLPCodec.decode(dgram.data),
               case .srvRqst(let req) = pkt.body {
                capture.record(version: pkt.version, req: req, rawWire: dgram.data)
            }
        }
        defer { Task { await bus.unsubscribe(subID) } }

        let ua = SLPUserAgent(targetPort: SLPConstants.port, bus: bus)
        _ = try await ua.discoverAFPServers(
            scopes: [SLPConstants.defaultScope],
            versions: [.v1, .v2],
            timeout: .milliseconds(200),
            retries: 1
        )

        let captured = capture.snapshot()
        let v1Reqs = captured.filter { $0.version == .v1 }
        let v2Reqs = captured.filter { $0.version == .v2 }
        #expect(!v1Reqs.isEmpty)
        #expect(!v2Reqs.isEmpty)

        // Every SLPv1 SrvRqst MUST carry empty scope [] (wire predicate `<type>///`, NEVER `DEFAULT`)!
        for item in v1Reqs {
            #expect(item.req.scopes.isEmpty)
            let wireString = String(decoding: item.rawWire, as: UTF8.self)
            #expect(!wireString.contains("DEFAULT"))
            #expect(wireString.contains("\(item.req.serviceType)///"))
        }

        // Every SLPv2 SrvRqst MUST still carry ["DEFAULT"] per RFC 2608 / Mac OS 9.2.2 `SLPPlugin 1.1.5`!
        for item in v2Reqs {
            #expect(item.req.scopes == ["DEFAULT"])
        }

        // Custom explicit scopes (non-DEFAULT) must pass through verbatim on SLPv1
        capture.clear()
        _ = try await ua.discover(
            serviceTypes: ["afp"],
            scopes: ["ENGINEERING"],
            versions: [.v1],
            timeout: .milliseconds(200),
            retries: 1
        )
        let customV1 = capture.snapshot()
        #expect(customV1.count == 1)
        let firstCustomV1 = try #require(customV1.first)
        #expect(firstCustomV1.req.scopes == ["ENGINEERING"])
    }

    @Test("Multi-homed SLPServiceAgent returns only peer-subnet URLs and SAAdvert address")
    func multiHomedSubnetSelectionForPeer() throws {
        let subnets = try [
            #require(SLPIPv4Subnet(address: "192.168.180.115", netmask: "255.255.255.0")),
            #require(SLPIPv4Subnet(address: "100.83.155.88", netmask: "255.255.255.255")),
            #require(SLPIPv4Subnet(address: "192.168.139.3", netmask: "255.255.254.0")),
            #require(SLPIPv4Subnet(address: "192.168.105.1", netmask: "255.255.255.0")),
        ]
        let regs = [
            SLPServiceRegistration.afpOverTCP(name: "AfterTalk-SLP", host: "192.168.180.115", port: 548),
            SLPServiceRegistration.afpOverTCP(name: "AfterTalk-SLP", host: "100.83.155.88", port: 548),
            SLPServiceRegistration.afpOverTCP(name: "AfterTalk-SLP", host: "192.168.139.3", port: 548),
            SLPServiceRegistration.afpOverTCP(name: "AfterTalk-SLP", host: "192.168.105.1", port: 548),
        ]
        let allLocal = Set(subnets.map(\.address))

        // Peer on bridge101 (192.168.105.2) must receive ONLY the 192.168.105.1 registration & SA address
        let selected = SLPServiceAgent.selectRegistrationsForPeer(
            peerHost: "192.168.105.2",
            registrations: regs,
            localSubnets: subnets,
            fallbackLocalAddresses: allLocal
        )
        #expect(selected.registrations.count == 1)
        #expect(selected.registrations.first?.url.contains("192.168.105.1") == true)
        #expect(selected.localAddresses == ["192.168.105.1"])

        // End-to-end SrvRply for bare "afp" (Mac OS 9.2.2 Network Browser) returns solely the reachable URL
        let req = SLPPacket(
            version: .v2,
            xid: 0x4242,
            body: .srvRqst(SLPSrvRqst(prList: [], serviceType: "afp", scopes: ["DEFAULT"], predicate: "", spi: ""))
        )
        let reply = try #require(SLPServiceResponder.handleRequest(
            req,
            registrations: selected.registrations,
            localAddresses: selected.localAddresses,
            receivedViaMulticast: true
        ))
        if case .srvRply(let r) = reply.body {
            #expect(r.entries.count == 1)
            #expect(r.entries[0].url == "afp://192.168.105.1/?NAME=AfterTalk-SLP")
        } else {
            Issue.record("Expected SrvRply")
        }
    }
}

private final class CapturedSrvRqstBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(version: SLPVersion, req: SLPSrvRqst, rawWire: Data)] = []

    func record(version: SLPVersion, req: SLPSrvRqst, rawWire: Data) {
        lock.withLock { items.append((version, req, rawWire)) }
    }

    func clear() {
        lock.withLock { items.removeAll() }
    }

    func snapshot() -> [(version: SLPVersion, req: SLPSrvRqst, rawWire: Data)] {
        lock.withLock { items }
    }
}

private final class AttemptTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var afpXIDs: [UInt16] = []
    private var lprXIDs: [UInt16] = []
    private var afpSecondPRList: [String] = []
    private var lprSecondPRList: [String] = []

    func record(serviceKey: String, xid: UInt16, prList: [String]) -> Int {
        lock.withLock {
            let n = (counts[serviceKey] ?? 0) + 1
            counts[serviceKey] = n
            if serviceKey == "afpovertcp" {
                afpXIDs.append(xid)
                if n == 2 { afpSecondPRList = prList }
            } else if serviceKey == "lpr" {
                lprXIDs.append(xid)
                if n == 2 { lprSecondPRList = prList }
            }
            return n
        }
    }

    func snapshot() -> (afpXIDs: [UInt16], lprXIDs: [UInt16], afpSecondPRList: [String], lprSecondPRList: [String]) {
        lock.withLock { (afpXIDs, lprXIDs, afpSecondPRList, lprSecondPRList) }
    }

    @Test("A peer is told only addresses that it can reach", arguments: [
        // A cable without a DHCP server: self-assigned addresses on both ends, and Wi-Fi beside it.
        ("169.254.9.9", ["169.254.1.1"]), ("192.168.1.9", ["192.168.1.5"]),
        // Behind a router.
        ("10.9.9.9", ["192.168.1.5"]), ("127.0.0.1", ["127.0.0.1", "169.254.1.1", "192.168.1.5"]),
    ])
    func reachableAddresses(peer: String, expected: [String]) {
        let registrations = ["127.0.0.1", "169.254.1.1", "192.168.1.5"].map {
            SLPServiceRegistration.afpOverTCP(name: "Server", host: $0, port: 548)
        }
        let selected = SLPServiceAgent.selectRegistrationsForPeer(
            peerHost: peer, registrations: registrations,
            localSubnets: [
                SLPIPv4Subnet(address: "169.254.1.1", addressValue: 0xA9FE_0101, netmask: 0xFFFF_0000),
                SLPIPv4Subnet(address: "192.168.1.5", addressValue: 0xC0A8_0105, netmask: 0xFFFF_FF00),
            ],
            fallbackLocalAddresses: ["169.254.1.1", "192.168.1.5"]
        )
        let hosts = selected.registrations.compactMap { SLPServiceURL.parse($0.url)?.host }
        #expect(hosts.sorted() == expected)
        #expect(peer == "127.0.0.1" || selected.localAddresses == Set(expected))
    }
}
