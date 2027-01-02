// NetBootProtocolResponder.swift
// NetBootServer
//
// Decides how to answer the packets of a Mac that starts up from the network.

public import Foundation
public import Utilities

// MARK: - NetBoot Responder State Machine (ProxyDHCP BSDP + Filtered NetBoot 1.0)

/// Descriptor of a servable NetBoot image set passed into ``NetBootProtocolResponder``.
public struct NetBootAdvertisedImage: Sendable, Equatable, Identifiable {
    /// Unique 32-bit Apple BSDP image identifier.
    public let id: BSDPImageID
    /// Human-readable display name (e.g. `"Mac OS 9.2.2 NetBoot"`).
    public var name: String
    /// Relative path served via TFTP for the Open Firmware booter (e.g. `"MacOS9.nbi/Mac OS ROM"`).
    public var booterTFTPPath: String
    /// Relative path of the read-only shared system disk image on the AFP share (e.g. `"MacOS9.nbi/NetBoot HD.img"`).
    /// Emitted in top-level DHCP tag `234` (`DHCP_TAG_SSW_BOOT`) for Classic Mac OS 9 (`kind == 0`).
    public var systemImageRelativePath: String
    /// Optional relative path of a secondary private/applications disk image on the AFP share
    /// (e.g. `"MacOS92Default.nbi/Applications HD.img"` from `NBImageInfo.plist` `PrivateImage`).
    /// Emitted in top-level DHCP tag `235` (`DHCP_TAG_SSW_PRIVATE`) for Classic Mac OS 9 (`kind == 0`).
    public var privateImageRelativePath: String?
    /// The kinds of Mac that can start from it (`"ppc"`, `"i386"`). Empty: any.
    public var architectures: [String]
    /// Booters that are for one kind of Mac only, by architecture. Others get ``booterTFTPPath``.
    public var bootersByArchitecture: [String: String]
    /// Whether this image is advertised as BSDP `Default Boot Image ID` (sub-option 7).
    public var isDefault: Bool

    /// Create an advertised NetBoot image descriptor.
    public init(
        id: BSDPImageID,
        name: String,
        booterTFTPPath: String,
        systemImageRelativePath: String,
        privateImageRelativePath: String? = nil,
        architectures: [String] = ["ppc"],
        bootersByArchitecture: [String: String] = [:],
        isDefault: Bool = false
    ) {
        self.id = id
        self.name = name
        self.booterTFTPPath = booterTFTPPath
        self.systemImageRelativePath = systemImageRelativePath
        self.privateImageRelativePath = privateImageRelativePath
        self.architectures = architectures
        self.bootersByArchitecture = bootersByArchitecture
        self.isDefault = isDefault
    }

    /// Whether a Mac that names `architecture` in its vendor class can start from this image. One that
    /// names none may try.
    func supports(_ architecture: String) -> Bool {
        architecture.isEmpty || architectures.isEmpty
            || architectures.contains { $0.lowercased() == architecture.lowercased() }
    }

    /// The booter for a Mac of `architecture`.
    func booterPath(for architecture: String) -> String {
        bootersByArchitecture[architecture.lowercased()] ?? booterTFTPPath
    }
}

extension [NetBootAdvertisedImage] {
    /// The image a Mac gets that asks for none: the default one, if it can start from that.
    func defaultImage(for architecture: String) -> NetBootAdvertisedImage? {
        let usable = filter { $0.supports(architecture) }
        return usable.first(where: \.isDefault) ?? usable.first
    }
}

/// Non-overlapping IPv4 allocation pool for optional Classic NetBoot 1.0 BOOTP mode.
public struct NetBoot1IPRange: Sendable, Equatable {
    public var start: NetBootIPv4
    public var end: NetBootIPv4

    /// Create an inclusive IPv4 range; returns `nil` if `start > end`.
    public init?(start: NetBootIPv4, end: NetBootIPv4) {
        guard start.rawValue <= end.rawValue else { return nil }
        self.start = start
        self.end = end
    }

    /// Parse `"startIP-endIP"` (e.g. `"172.29.84.200-172.29.84.219"`).
    public init?(rangeString: String) {
        let parts = rangeString.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let s = NetBootIPv4(string: String(parts[0])),
              let e = NetBootIPv4(string: String(parts[1])) else {
            return nil
        }
        self.init(start: s, end: e)
    }

    /// Whether `ip` lies within `[start, end]` inclusive.
    public func contains(_ ip: NetBootIPv4) -> Bool {
        ip.rawValue >= start.rawValue && ip.rawValue <= end.rawValue
    }

    /// Total number of addresses in `[start, end]` (clamped safely for full `0.0.0.0...255.255.255.255` range).
    public var count: UInt32 {
        UInt32(clamping: UInt64(end.rawValue) - UInt64(start.rawValue) + 1)
    }

    /// Split a raw `"startIP-endIP"` range string into separate editable Start and End IP strings.
    public static func splitRangeText(_ raw: String) -> (start: String, end: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }
        let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            return (String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines), String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (String(trimmed), "")
    }

    /// Re-join separate Start and End IP strings into canonical `"startIP-endIP"` text (or `""` if both are empty).
    public static func joinRangeText(start: String, end: String) -> String {
        let s = start.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = end.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty && e.isEmpty { return "" }
        return "\(s)-\(e)"
    }
}

/// Ordered MAC-to-IPv4 static reservation entry for NetBoot 1.0 BOOTP editors and config serialization.
public struct NetBoot1StaticReservationEntry: Sendable, Equatable {
    public var mac: String
    public var ip: String

    public init(mac: String, ip: String) {
        self.mac = mac
        self.ip = ip
    }

    /// The pairs of a text with commas, semicolons or line ends between them, for ``reservation(from:)``.
    public static func pairs(in text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
            .map { $0.trimmingWhitespace() }
            .filter { !$0.isEmpty }
    }

    /// Reads one `"MAC=IP"` pair. Nil when it is not one.
    public static func reservation(from pair: String) -> (mac: NetBootMACAddress, ip: NetBootIPv4)? {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let mac = NetBootMACAddress(string: parts[0].trimmingWhitespace()),
              let ip = NetBootIPv4(string: parts[1].trimmingWhitespace()) else { return nil }
        return (mac, ip)
    }

    /// The valid pairs of a text, in order. When a Mac comes twice, its last address counts.
    public static func parseList(_ raw: String) -> [NetBoot1StaticReservationEntry] {
        var entries: [NetBoot1StaticReservationEntry] = []
        for (mac, ip) in pairs(in: raw).compactMap(reservation(from:)) {
            let entry = NetBoot1StaticReservationEntry(mac: mac.description, ip: ip.description)
            if let existing = entries.firstIndex(where: { $0.mac == entry.mac }) {
                entries[existing] = entry
            } else {
                entries.append(entry)
            }
        }
        return entries
    }

    /// Serialize ordered reservation entries into canonical comma-separated `"mac=ip"` text.
    public static func formatList(_ entries: [NetBoot1StaticReservationEntry]) -> String {
        entries.map { "\($0.mac)=\($0.ip)" }.joined(separator: ", ")
    }
}

/// Configuration for optional Classic NetBoot 1.0 BOOTP (`macnc`) mode.
///
/// **Safety invariant:** Disabled by default (`isEnabled == false`). When enabled, the responder
/// STILL strictly ignores every non-Apple DHCP/BOOTP packet and ONLY assigns an IP address from
/// `reservations` (MAC-to-IP) or `ipRange` (explicit non-overlapping pool).
public struct NetBoot1Config: Sendable, Equatable {
    /// Disabled by default so AfterTalk never conflicts with an existing LAN DHCP server.
    public var isEnabled: Bool
    /// Optional explicit non-overlapping IPv4 range dedicated exclusively to NetBoot 1.0 Macs.
    public var ipRange: NetBoot1IPRange?
    /// Explicit MAC-to-IPv4 static reservations (`mac -> ip`), evaluated before `ipRange`.
    public var reservations: [NetBootMACAddress: NetBootIPv4]
    /// Subnet mask returned in DHCP Option 1 (default `255.255.255.0`).
    public var subnetMask: NetBootIPv4
    /// Optional default router returned in DHCP Option 3.
    public var router: NetBootIPv4?
    /// Optional DNS server returned in DHCP Option 6.
    public var dnsServer: NetBootIPv4?
    /// Lease time in seconds returned in DHCP Option 51.
    public var leaseTimeSeconds: UInt32

    /// Create a NetBoot 1.0 BOOTP configuration (disabled by default).
    public init(
        isEnabled: Bool = false,
        ipRange: NetBoot1IPRange? = nil,
        reservations: [NetBootMACAddress: NetBootIPv4] = [:],
        subnetMask: NetBootIPv4 = NetBootIPv4(255, 255, 255, 0),
        router: NetBootIPv4? = nil,
        dnsServer: NetBootIPv4? = nil,
        leaseTimeSeconds: UInt32 = BOOTPConstants.defaultNetBoot1LeaseSeconds
    ) {
        self.isEnabled = isEnabled
        self.ipRange = ipRange
        self.reservations = reservations
        self.subnetMask = subnetMask
        self.router = router
        self.dnsServer = dnsServer
        self.leaseTimeSeconds = leaseTimeSeconds
    }
}

/// Per-client shadow mount & filename details injected into BSDP `SELECT` and NetBoot 1.0 replies.
public struct NetBootShadowReplyInfo: Sendable, Equatable {
    /// AFP volume name exporting the shared read-only system `.img` files (e.g. `"NetBootImages"`).
    public var sharedVolumeName: String
    /// AFP volume name exporting per-client writable shadow `.img` files (e.g. `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Relative path to this client's slot 0 writable boot shadow `.img` inside `shadowVolumeName`
    /// (emitted in top-level DHCP tag `238` `DHCP_TAG_SSW_SHADOW_BOOT` for Classic Mac OS 9).
    public var shadowFileRelativePath: String
    /// Optional relative path to this client's slot 1 writable private shadow `.img` inside `shadowVolumeName`
    /// (emitted in top-level DHCP tag `239` `DHCP_TAG_SSW_SHADOW_PRIVATE` when present).
    public var privateShadowFileRelativePath: String?
    /// Assigned Classic Mac machine name (e.g. `"NetBoot-112233"`, emitted in top-level DHCP tag `237`).
    public var machineName: String
    /// AFP username emitted in top-level DHCP tag `232` (`DHCP_TAG_USER_NAME`) for `.LANDisk` `"Cleartxt Passwrd"`.
    public var afpUsername: String
    /// AFP password (`<= 8` ASCII bytes) emitted in top-level DHCP tag `233` (`DHCP_TAG_PASSWORD`).
    public var afpPassword: String

    /// Create shadow reply metadata.
    public init(
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        shadowFileRelativePath: String,
        privateShadowFileRelativePath: String? = nil,
        machineName: String,
        afpUsername: String = BOOTPConstants.defaultNetBootAFPUsername,
        afpPassword: String = BOOTPConstants.defaultNetBootAFPPassword
    ) {
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.shadowFileRelativePath = shadowFileRelativePath
        self.privateShadowFileRelativePath = privateShadowFileRelativePath
        self.machineName = machineName
        self.afpUsername = afpUsername
        self.afpPassword = afpPassword
    }
}

/// Reply produced by ``NetBootProtocolResponder/handleRequest(_:shadowProvider:)``.
public struct NetBootResponderReply: Sendable, Equatable {
    /// Protocol mode that handled this packet.
    public enum Kind: String, Sendable, Equatable {
        case bsdpList = "BSDP LIST"
        case bsdpSelect = "BSDP SELECT"
        case bsdpFailed = "BSDP FAILED"
        case netBoot1BOOTP = "NetBoot 1.0"
    }

    /// Outbound `BOOTREPLY` packet ready to encode and transmit.
    public let packet: BOOTPPacket
    /// UDP destination port (`replyPort` from BSDP sub-option 5, or standard port `68`).
    public let destinationPort: UInt16
    /// Whether the reply should be sent to `255.255.255.255` instead of unicast `ciaddr`/source IP.
    public let shouldBroadcast: Bool
    /// Classification for logging and GUI activity tables.
    public let kind: Kind
    /// Client MAC address formatted as `"xx:xx:xx:xx:xx:xx"`.
    public let clientMAC: String
    /// Assigned IPv4 address for NetBoot 1.0 BOOTP, or `nil` for ProxyDHCP BSDP (`yiaddr == 0.0.0.0`).
    public let assignedIP: NetBootIPv4?
    /// Image name selected/served, if applicable.
    public let imageName: String?
    /// Client hardware architecture/model string from Option 60, if present.
    public let clientHardware: String?
}

/// Pure-Swift, WASI-safe BSDP ProxyDHCP + optional filtered NetBoot 1.0 BOOTP state machine.
///
/// Key safety guarantees:
/// 1. **ProxyDHCP BSDP (`AAPLBSDPC`)** ONLY answers `DHCPINFORM` packets whose Option 60 begins
///    with `"AAPLBSDPC"`, and ALWAYS sets `yiaddr = 0.0.0.0` so the LAN's primary DHCP server is
///    never disrupted.
/// 2. **NetBoot 1.0 BOOTP (`macnc`)** is disabled by default; when enabled, it strictly ignores
///    every non-Apple packet and allocates ONLY from explicit MAC reservations or an explicit
///    non-overlapping IP pool.
public struct NetBootProtocolResponder: Sendable {
    /// IPv4 address of this NetBoot server (advertised in `siaddr`, Option 54, BSDP tag 3, and AFP URLs).
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port where `AFPServer` is serving `NetBootImages` & `NetBootClients` (default `548`).
    public var afpPort: UInt16
    /// Server name placed in the BOOTP `sname` header field and NetBoot 1.0 Server Info (tag 233).
    public var serverName: String
    /// BSDP server priority (`0...65535`, higher preferred).
    public var serverPriority: UInt16
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Read-write per-client shadow AFP volume name (default `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Available NetBoot image sets.
    public var images: [NetBootAdvertisedImage]
    /// Optional Classic NetBoot 1.0 BOOTP settings (disabled by default).
    public var netBoot1: NetBoot1Config

    /// Active NetBoot 1.0 dynamic pool allocations (`MAC -> IPv4`) so retries receive the same IP.
    public private(set) var netBoot1Allocations: [NetBootMACAddress: NetBootIPv4] = [:]
    /// When each entry of `netBoot1Allocations` may be given to another Mac.
    private var netBoot1Expirations: [NetBootMACAddress: Date] = [:]
    /// Seconds an address stays reserved after a DHCPOFFER (RFC 2131 §3.1 step 2).
    private static let offerHoldSeconds: TimeInterval = 120
    /// Shortest reservation for a plain BOOTP client. BOOTP has no lease (RFC 1534 §2), so the
    /// client never renews and would keep using the address after a short lease.
    private static let minimumBOOTPHoldSeconds: TimeInterval = 86_400

    /// Create a NetBoot protocol responder.
    public init(
        serverIP: NetBootIPv4,
        afpPort: UInt16 = 548,
        serverName: String = "AfterTalk",
        serverPriority: UInt16 = BOOTPConstants.defaultServerPriority,
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        images: [NetBootAdvertisedImage] = [],
        netBoot1: NetBoot1Config = NetBoot1Config()
    ) {
        self.serverIP = serverIP
        self.afpPort = afpPort
        self.serverName = serverName
        self.serverPriority = serverPriority
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.images = images
        self.netBoot1 = netBoot1
    }

    /// Process an incoming BOOTP/DHCP `BOOTREQUEST` packet and synthesize a reply if and only if
    /// it belongs to an Apple BSDP client (or an explicitly eligible Classic NetBoot 1.0 client).
    ///
    /// Returns `nil` (silent ignore) for ALL non-Apple DHCP/BOOTP traffic, BSDP `SELECT` messages
    /// targeted at a different BSDP server IP, or NetBoot 1.0 requests with no available reservation/pool IP.
    ///
    /// - Parameter now: Current time, used for NetBoot 1.0 lease expiry.
    public mutating func handleRequest(
        _ request: BOOTPPacket,
        now: Date = Date(),
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        // Only handle client-to-server BOOTREQUEST packets (RFC 2131 §2).
        guard request.op == .bootRequest else { return nil }
        guard let mac = request.clientMAC else { return nil }

        let vendorClass = request.vendorClassIdentifier
        let msgType = request.dhcpMessageType

        // Path A: Apple BSDP over DHCPINFORM (RFC 2131 §4.3.5 + Apple BSDP.doc).
        if msgType == .inform,
           let vendorClass,
           let bsdpVendor = BSDPVendorClass.parse(vendorClass),
           let opt43 = request.optionValue(.vendorSpecificInformation),
           let bsdp = try? BSDPOptions.parse(opt43) {
            return handleBSDPInform(
                request: request,
                mac: mac,
                vendor: bsdpVendor,
                bsdp: bsdp,
                shadowProvider: shadowProvider
            )
        }

        // Path B: Optional strictly-filtered Classic NetBoot 1.0 BOOTP (`macnc`, disabled by default).
        if netBoot1.isEnabled {
            let isMacNCVendor = vendorClass.map { vc in
                vc.lowercased() == BOOTPConstants.macNCVendorClass
                    || vc.hasPrefix(BOOTPConstants.bsdpVendorClassPrefix)
            } ?? false

            // Classic Mac OS NetBoot 1.0 clients emit tag 230 (`DHCP_TAG_SERVER_VERS`) as a TOP-LEVEL
            // DHCP option (`Mac OS ROM` `FUN_0020c980`, `NetBoot Desktop Admin` `.DecodeDHCP_Tags @ 0x1007980c`).
            let hasMacNCTopLevelOptions = MacNCOptions.parse(from: request.options).serverVersion != nil

            // Strictly ignore every non-Apple client!
            guard isMacNCVendor || hasMacNCTopLevelOptions else {
                return nil
            }

            // NetBoot 1.0 clients send either pure BOOTP (no Option 53) or DHCPDISCOVER/DHCPREQUEST.
            if msgType == nil || msgType == .discover || msgType == .request {
                return handleNetBoot1Request(
                    request: request,
                    mac: mac,
                    vendorClass: vendorClass,
                    dhcpType: msgType,
                    now: now,
                    shadowProvider: shadowProvider
                )
            }
        }

        // Strictly ignore all non-Apple / non-BSDP DHCP traffic.
        return nil
    }

    // MARK: - BSDP ProxyDHCP Handler

    /// Handle an Apple BSDP `DHCPINFORM` (`LIST` or `SELECT`) without ever assigning `yiaddr`.
    private func handleBSDPInform(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        vendor: BSDPVendorClass,
        bsdp: BSDPOptions,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        guard !images.isEmpty else { return nil }
        let inform = BSDPInform(request: request, mac: mac, vendor: vendor, bsdp: bsdp)
        switch bsdp.messageType {
        case .list:
            return listImages(for: inform)
        case .select:
            // Apple BSDP.doc: a SELECT that names another BSDP server (sub-option 3) is for that server only.
            if let targetServer = bsdp.serverIdentifier, targetServer != serverIP {
                return nil
            }
            let requestedID = bsdp.selectedBootImageID
            let selected = requestedID.flatMap { id in images.first(where: { $0.id == id }) }
                ?? images.defaultImage(for: vendor.architecture)
            guard let image = selected, requestedID == nil || image.id == requestedID else {
                return refuseSelection(of: inform)
            }
            return confirmSelection(of: image, for: inform, shadow: shadowProvider(mac, image))
        case .failed, nil:
            return nil
        }
    }

    /// A BSDP request with what every reply to it needs.
    private struct BSDPInform {
        let request: BOOTPPacket
        let mac: NetBootMACAddress
        let vendor: BSDPVendorClass
        let bsdp: BSDPOptions

        /// BSDP sub-option 5 overrides UDP port 68 when it is there and not zero.
        var replyPort: UInt16 {
            guard let port = bsdp.replyPort, port > 0 else { return BOOTPConstants.clientPort }
            return port
        }

        var hardware: String? {
            let label = vendor.systemIdentifier.map { "\(vendor.architecture)/\($0)" } ?? vendor.architecture
            return label.isEmpty ? nil : label
        }
    }

    /// Answers a LIST with the images that fit the client's kind of Mac and its attribute filter (sub-option 11).
    private func listImages(for inform: BSDPInform) -> NetBootResponderReply? {
        let filter = inform.bsdp.attributesFilterList
        let matching = images.filter { image in
            image.supports(inform.vendor.architecture)
                && (filter.isEmpty || filter.contains(image.id.attributesWord))
        }
        guard !matching.isEmpty else { return nil }

        let defaultImage = matching.first(where: \.isDefault) ?? matching[0]
        // The default image comes first, because entries are dropped from the end below.
        var listEntries = ([defaultImage] + matching.filter { $0.id != defaultImage.id })
            .map { BSDPImageListEntry(imageID: $0.id, name: $0.name) }

        func makeReply() -> BOOTPPacket {
            let replyBSDP = BSDPOptions(
                messageType: .list,
                serverIdentifier: serverIP,
                serverPriority: serverPriority,
                defaultBootImageID: defaultImage.id,
                bootImageList: listEntries
            )
            // Emit Option 43 split strictly on complete sub-option boundaries so `Startup Disk 9.2.6`
            // (`FUN_1001a174` line 77 -> `FUN_1001a278`) parses every chunk cleanly without RFC 3396 concat.
            return bsdpAcknowledgement(of: inform.request, options: replyBSDP.encodeDHCPOptions())
        }

        var reply = makeReply()
        // The client may limit the size of a reply, IP and UDP headers included; every client takes 576 bytes
        // (RFC 2132 §9.10). Leave out the last images rather than send a list it can't receive.
        if let limitBytes = inform.request.optionValue(.maxMessageSize), limitBytes.count == 2 {
            let announced = limitBytes.reduce(0) { $0 << 8 | Int($1) }
            let limit = max(576, announced) - 28
            while listEntries.count > 1, reply.encode().count > limit {
                listEntries.removeLast()
                reply = makeReply()
            }
        }

        return bsdpReply(reply, to: inform, kind: .bsdpList, imageName: defaultImage.name)
    }

    /// Answers a SELECT of an image this server doesn't have with BSDP FAILED (3).
    private func refuseSelection(of inform: BSDPInform) -> NetBootResponderReply {
        let failure = BSDPOptions(messageType: .failed, serverIdentifier: serverIP)
        let reply = bsdpAcknowledgement(
            of: inform.request,
            options: [DHCPRawOption(code: .vendorSpecificInformation, value: failure.encode())]
        )
        return bsdpReply(reply, to: inform, kind: .bsdpFailed, imageName: nil)
    }

    /// Answers a SELECT with where the client finds its booter, the system disk and its shadow image.
    private func confirmSelection(
        of image: NetBootAdvertisedImage,
        for inform: BSDPInform,
        shadow: NetBootShadowReplyInfo
    ) -> NetBootResponderReply {
        var options: [DHCPRawOption] = []
        if image.id.kind == .macOS9 {
            // Classic Mac OS 9 BSDP SELECT ACK (`kind == 0`):
            // Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020d234` + `FUN_0020c980`):
            // Open Firmware saves this SELECT ACK in `/chosen/bsdp-response`. `Mac OS ROM` walks
            // `/chosen/dhcp-response` and then `/chosen/bsdp-response` at offset 240, reading ONLY
            // top-level DHCP options `230, 232, 233, 234, [235], 237, 238, [239]`.
            // Option 17 (`root-path`) and Option 43 sub-options `128/129/130` are Mac OS X ONLY and
            // are explicitly ignored by `Mac OS ROM`!
            let replyBSDP = BSDPOptions(
                messageType: .select,
                serverIdentifier: serverIP,
                selectedBootImageID: image.id
            )
            options.append(contentsOf: replyBSDP.encodeDHCPOptions())
            let macNCOpts = buildMacNCOptions(image: image, shadow: shadow, includeServerInfo: false)
            options.append(contentsOf: macNCOpts.encodeOptions())
        } else {
            // Mac OS X (`kind == 1/2`) & Diagnostics (`kind == 3`): Option 17 `root-path` +
            // Option 43 sub-options `128/129/130` (`shadowMountPath`, `shadowFilePath`, `machineName`).
            let rootAFPURL = Self.makeAFPURL(
                serverIP: serverIP,
                port: afpPort,
                volume: shadow.sharedVolumeName,
                relativePath: image.systemImageRelativePath,
                username: shadow.afpUsername,
                password: shadow.afpPassword
            )
            let shadowMountAFPURL = Self.makeAFPURL(
                serverIP: serverIP,
                port: afpPort,
                volume: shadow.shadowVolumeName,
                relativePath: nil,
                username: shadow.afpUsername,
                password: shadow.afpPassword
            )
            let replyBSDP = BSDPOptions(
                messageType: .select,
                serverIdentifier: serverIP,
                selectedBootImageID: image.id,
                shadowMountPath: shadowMountAFPURL,
                shadowFilePath: shadow.shadowFileRelativePath,
                machineName: shadow.machineName
            )
            options.append(DHCPRawOption(code: .rootPath, value: Data(rootAFPURL.utf8)))
            options.append(contentsOf: replyBSDP.encodeDHCPOptions())
        }

        let reply = bsdpAcknowledgement(
            of: inform.request,
            bootFile: image.booterPath(for: inform.vendor.architecture),
            options: options
        )
        return bsdpReply(reply, to: inform, kind: .bsdpSelect, imageName: image.name)
    }

    /// A DHCPACK with Apple's vendor class and `options`. `siaddr` names the TFTP server and `bootFile` the booter.
    ///
    /// A BSDP server answers beside the real DHCP server, so `yiaddr` must stay 0.0.0.0: it never assigns an address.
    private func bsdpAcknowledgement(
        of request: BOOTPPacket,
        bootFile: String = "",
        options: [DHCPRawOption]
    ) -> BOOTPPacket {
        BOOTPPacket(
            op: .bootReply,
            htype: request.htype,
            hlen: request.hlen,
            xid: request.xid,
            flags: request.flags,
            ciaddr: request.ciaddr,
            yiaddr: .zero,
            siaddr: serverIP,
            giaddr: request.giaddr,
            chaddr: request.chaddr,
            sname: serverName,
            file: bootFile,
            hasDHCPMagicCookie: true,
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
            ] + options
        )
    }

    private func bsdpReply(
        _ packet: BOOTPPacket,
        to inform: BSDPInform,
        kind: NetBootResponderReply.Kind,
        imageName: String?
    ) -> NetBootResponderReply {
        NetBootResponderReply(
            packet: packet,
            destinationPort: inform.replyPort,
            shouldBroadcast: inform.request.ciaddr == .zero || inform.request.isBroadcastRequested,
            kind: kind,
            clientMAC: inform.mac.description,
            assignedIP: nil,
            imageName: imageName,
            clientHardware: inform.hardware
        )
    }

    // MARK: - Classic NetBoot 1.0 BOOTP (`macnc`) Handler

    /// Handle a strictly-filtered Classic NetBoot 1.0 BOOTP / DHCP request from a 1999 B&W G3 or iMac G3.
    private mutating func handleNetBoot1Request(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        vendorClass: String?,
        dhcpType: DHCPMessageType?,
        now: Date,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        guard let image = images.defaultImage(for: "ppc") else { return nil }
        // A DHCPREQUEST that names another server declines our offer (RFC 2131 §4.3.2).
        let chosenServer = request.serverIdentifier
        if dhcpType == .request, let chosenServer, chosenServer != serverIP { return nil }
        let isKnownClient = netBoot1.reservations[mac] != nil || netBoot1Allocations[mac] != nil
        let requested = request.optionValue(.requestedIPAddress).flatMap { NetBootIPv4(bytes: Array($0)) }
            ?? (request.ciaddr == .zero ? nil : request.ciaddr)
        // Without a server identifier the client confirms or renews an address. If it has none from here, another
        // server gave it the address, and only that one may answer.
        if dhcpType == .request, chosenServer == nil, requested != nil, !isKnownClient { return nil }
        guard let assignedIP = allocateNetBoot1IP(for: mac, dhcpType: dhcpType, now: now) else {
            // No static reservation and no free pool IP -> silently ignore!
            return nil
        }
        if dhcpType == .request, let requested, requested != assignedIP {
            return netBoot1Refusal(request: request, mac: mac, image: image, vendorClass: vendorClass)
        }

        let shadow = shadowProvider(mac, image)
        // Build authentic top-level DHCP options `230–239` (`0xE6–0xEF`) per `Mac OS ROM 9.6.1`
        // (`FUN_0020c980`) and `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`).
        // NEVER wrap `macnc` options inside DHCP Option 43 (`0x2B`)!
        let macNCOpts = buildMacNCOptions(image: image, shadow: shadow, includeServerInfo: true)

        var options: [DHCPRawOption] = []
        if let dhcpType {
            // DHCPDISCOVER -> DHCPOFFER (2); DHCPREQUEST -> DHCPACK (5).
            let replyType: DHCPMessageType = (dhcpType == .discover) ? .offer : .ack
            options.append(DHCPRawOption(code: .dhcpMessageType, value: Data([replyType.rawValue])))
            options.append(DHCPRawOption(code: .leaseTime, value: Self.be32Data(netBoot1.leaseTimeSeconds)))
        }
        options.append(DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)))
        options.append(DHCPRawOption(code: .subnetMask, value: Data(netBoot1.subnetMask.bytes)))
        if let router = netBoot1.router {
            options.append(DHCPRawOption(code: .router, value: Data(router.bytes)))
        }
        if let dns = netBoot1.dnsServer {
            options.append(DHCPRawOption(code: .dnsServer, value: Data(dns.bytes)))
        }
        options.append(DHCPRawOption(code: .hostName, value: Data(shadow.machineName.utf8)))
        options.append(DHCPRawOption(
            code: .vendorClassIdentifier,
            value: Data((vendorClass ?? BOOTPConstants.macNCVendorClass).utf8)
        ))
        options.append(contentsOf: macNCOpts.encodeOptions())

        let reply = BOOTPPacket(
            op: .bootReply,
            htype: request.htype,
            hlen: request.hlen,
            hops: 0,
            xid: request.xid,
            secs: 0,
            flags: request.flags,
            ciaddr: request.ciaddr,
            yiaddr: assignedIP,
            siaddr: serverIP,
            giaddr: request.giaddr,
            chaddr: request.chaddr,
            sname: serverName,
            file: image.booterPath(for: "ppc"),
            hasDHCPMagicCookie: true,
            options: options
        )

        return NetBootResponderReply(
            packet: reply,
            destinationPort: BOOTPConstants.clientPort,
            shouldBroadcast: request.ciaddr == .zero || request.isBroadcastRequested,
            kind: .netBoot1BOOTP,
            clientMAC: mac.description,
            assignedIP: assignedIP,
            imageName: image.name,
            clientHardware: vendorClass ?? "macnc"
        )
    }

    /// DHCPNAK for a request for an address other than the client's own (RFC 2131 §4.3.2, table 3 in §4.3.1). The
    /// client then starts over with DHCPDISCOVER.
    private func netBoot1Refusal(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        image: NetBootAdvertisedImage,
        vendorClass: String?
    ) -> NetBootResponderReply {
        let reply = BOOTPPacket(
            op: .bootReply,
            htype: request.htype,
            hlen: request.hlen,
            hops: 0,
            xid: request.xid,
            secs: 0,
            flags: request.flags,
            ciaddr: .zero,
            yiaddr: .zero,
            siaddr: .zero,
            giaddr: request.giaddr,
            chaddr: request.chaddr,
            sname: "",
            file: "",
            hasDHCPMagicCookie: true,
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.nak.rawValue])),
                DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
            ]
        )
        return NetBootResponderReply(
            packet: reply,
            destinationPort: BOOTPConstants.clientPort,
            // The address in the request is not valid, so only a broadcast is sure to arrive.
            shouldBroadcast: true,
            kind: .netBoot1BOOTP,
            clientMAC: mac.description,
            assignedIP: nil,
            imageName: image.name,
            clientHardware: vendorClass ?? "macnc"
        )
    }

    /// Build authentic top-level Classic Mac NetBoot DHCP options (`230–239`) shared by
    /// Classic Mac OS 9 BSDP `SELECT` ACK (`kind == 0`, `/chosen/bsdp-response`) and
    /// NetBoot 1.0 BOOTP replies (`/chosen/bootp-response`).
    ///
    /// Verified against `Mac OS ROM 9.6.1` (`FUN_0020d234`, `FUN_0020c980`, `FUN_0020c788`) and
    /// `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`, `.InitCOWShadowMap @ 0x10001ab4`).
    private func buildMacNCOptions(
        image: NetBootAdvertisedImage,
        shadow: NetBootShadowReplyInfo,
        includeServerInfo: Bool
    ) -> MacNCOptions {
        let sharedComponents = image.systemImageRelativePath
            .split(separator: "/")
            .map(String.init)
        let privateComponents = image.privateImageRelativePath?
            .split(separator: "/")
            .map(String.init)
        let shadowComponents = shadow.shadowFileRelativePath
            .split(separator: "/")
            .map(String.init)
        let privateShadowComponents = shadow.privateShadowFileRelativePath?
            .split(separator: "/")
            .map(String.init)

        // `.LANDisk` hardcodes `"Cleartxt Passwrd"` with no guest fallback; fall back to default
        // NetBoot credentials if caller left username empty so tags 232 & 233 are always populated.
        let effectiveUser = shadow.afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPUsername : shadow.afpUsername
        let effectivePass = shadow.afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPPassword : shadow.afpPassword

        let bootPath = MacNCAFPPath(
            serverIP: serverIP,
            serverPort: afpPort,
            volumeName: shadow.sharedVolumeName,
            directoryID: 2,
            pathComponents: sharedComponents
        )
        let privatePath: MacNCAFPPath? = (privateComponents?.isEmpty == false)
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.sharedVolumeName,
                directoryID: 2,
                pathComponents: privateComponents!
            )
            : nil
        let shadowBootPath: MacNCAFPPath? = !shadowComponents.isEmpty
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.shadowVolumeName,
                directoryID: 2,
                pathComponents: shadowComponents
            )
            : nil
        let shadowPrivatePath: MacNCAFPPath? = (privateShadowComponents?.isEmpty == false)
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.shadowVolumeName,
                directoryID: 2,
                pathComponents: privateShadowComponents!
            )
            : nil

        return MacNCOptions(
            serverVersion: 0,
            serverInfo: includeServerInfo ? serverName : nil,
            userName: effectiveUser,
            password: effectivePass,
            bootImagePath: bootPath,
            privateImagePath: privatePath,
            vmFilePath: nil,
            machineName: shadow.machineName,
            shadowBootImagePath: shadowBootPath,
            shadowPrivateImagePath: shadowPrivatePath
        )
    }

    /// Whether the NetBoot 1.0 pool address of `mac` is still leased at `now`.
    public func isNetBoot1LeaseActive(for mac: NetBootMACAddress, now: Date = Date()) -> Bool {
        netBoot1Expirations[mac].map { $0 > now } ?? false
    }

    /// End of the reservation made by a reply to `dhcpType` at `now`.
    private func netBoot1Expiry(dhcpType: DHCPMessageType?, now: Date) -> Date {
        // RFC 2131 §3.3: 0xFFFFFFFF is an infinite lease.
        let lease = netBoot1.leaseTimeSeconds == .max
            ? Date.distantFuture
            : now.addingTimeInterval(TimeInterval(netBoot1.leaseTimeSeconds))
        switch dhcpType {
        case .discover: return now.addingTimeInterval(Self.offerHoldSeconds)
        case nil: return max(lease, now.addingTimeInterval(Self.minimumBOOTPHoldSeconds))
        default: return lease
        }
    }

    /// Resolve a NetBoot 1.0 IPv4 address for `mac`: static reservation first, then non-overlapping pool.
    ///
    /// Prefers an address that was never assigned, then the one whose lease expired longest ago
    /// (RFC 2131 §4.3.1).
    private mutating func allocateNetBoot1IP(
        for mac: NetBootMACAddress,
        dhcpType: DHCPMessageType?,
        now: Date
    ) -> NetBootIPv4? {
        let expiry = netBoot1Expiry(dhcpType: dhcpType, now: now)
        if let reserved = netBoot1.reservations[mac] {
            return reserved
        }
        if let existing = netBoot1Allocations[mac],
           let range = netBoot1.ipRange,
           range.contains(existing) {
            netBoot1Expirations[mac] = max(expiry, netBoot1Expirations[mac] ?? expiry)
            return existing
        }
        guard let range = netBoot1.ipRange else {
            return nil
        }

        let used = Set(netBoot1.reservations.values).union(netBoot1Allocations.values)
        var raw = range.start.rawValue
        while raw <= range.end.rawValue {
            let candidate = NetBootIPv4(rawValue: raw)
            if !used.contains(candidate) && candidate != serverIP {
                netBoot1Allocations[mac] = candidate
                netBoot1Expirations[mac] = expiry
                return candidate
            }
            if raw == UInt32.max { break }
            raw += 1
        }

        let reserved = Set(netBoot1.reservations.values)
        guard let oldest = netBoot1Expirations
            .filter({ entry in
                entry.value <= now
                    && netBoot1Allocations[entry.key].map { range.contains($0) && !reserved.contains($0) && $0 != serverIP } == true
            })
            .min(by: { $0.value < $1.value }),
            let address = netBoot1Allocations.removeValue(forKey: oldest.key) else {
            return nil
        }
        netBoot1Expirations.removeValue(forKey: oldest.key)
        netBoot1Allocations[mac] = address
        netBoot1Expirations[mac] = expiry
        return address
    }

    /// Construct a standard Apple NetBoot `afp://` URL (omitting `:548` when using the default DSI port).
    public static func makeAFPURL(
        serverIP: NetBootIPv4,
        port: UInt16,
        volume: String,
        relativePath: String?,
        username: String = "",
        password: String = ""
    ) -> String {
        let auth: String
        if !username.isEmpty {
            let encodedUser = percentEncodePathComponent(username)
            let encodedPass = percentEncodePathComponent(password)
            auth = password.isEmpty ? "\(encodedUser)@" : "\(encodedUser):\(encodedPass)@"
        } else {
            auth = ""
        }
        let portPart = port == 548 ? "" : ":\(port)"
        let encodedVol = percentEncodePathComponent(volume)
        if let relativePath, !relativePath.isEmpty {
            let encodedRel = relativePath
                .split(separator: "/")
                .map { percentEncodePathComponent(String($0)) }
                .joined(separator: "/")
            return "afp://\(auth)\(serverIP)\(portPart)/\(encodedVol)/\(encodedRel)"
        }
        return "afp://\(auth)\(serverIP)\(portPart)/\(encodedVol)"
    }

    /// Minimal RFC 3986 percent-encoder for AFP URL path components (WASI-safe, no Foundation CharacterSet quirks).
    private static func percentEncodePathComponent(_ input: String) -> String {
        let hex: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
        var out = ""
        for byte in input.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return out
    }

    private static func be32Data(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }
}
