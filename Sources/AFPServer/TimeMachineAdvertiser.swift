// TimeMachineAdvertiser.swift
// AFPServer
//
// Apple Time Machine over AFP (`_adisk._tcp.`) Bonjour / DNS-SD TXT record builder,
// MAC/stable-ID formatter, and Linux Avahi best-effort advertiser.
//
// Authoritative references:
// - Apple Time Machine Network Interface Specification (AFP 3.2+, Mac OS X 10.5–10.7)
// - RFC 6763 (DNS-Based Service Discovery, §6.1–§6.5 TXT Record Format)
// - Netatalk `etc/afpd/afp_mdns.c` & `etc/afpd/afp_avahi.c` (`_adisk._tcp`, port 9,
//   `sys=waMA=<MAC>,adVF=0x100`, `dk<N>=adVN=<VolumeName>,adVF=0x81|0xa1`)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import AppleTalkCore
import Dispatch
#endif
import Logging
import Utilities

/// Descriptor for a single AFP volume advertised in `_adisk._tcp.` TXT records (`dk<N>`).
///
/// Per Apple's Time Machine Network Interface Specification and Netatalk (`afp_mdns.c` /
/// `afp_avahi.c`), each writable volume enabled as a Time Machine destination receives one
/// sequential `dk0`, `dk1`, … TXT entry specifying its volume name (`adVN`), AirDisk volume
/// capability flags (`adVF`), and optional volume UUID (`adVU` when UUID/ACL support is active).
public struct AFPTimeMachineVolumeTarget: Sendable, Equatable {
    /// Advertised AFP volume name (matches `FPGetSrvrParms` / `FPGetVolParms`).
    public var volumeName: String
    /// Whether this volume advertises AFP UUID/ACL support (`adVF` bit `0x20` + `adVU`).
    /// AfterTalk's `AFPServer` does not advertise AFP ACLs/UUIDs (`kSupportsACLs`), so this
    /// defaults to `false` (`adVF=0x81`).
    public var supportsUUIDs: Bool
    /// Optional canonical RFC 4122 volume UUID string (`adVU=<UUID>`), emitted only when
    /// `supportsUUIDs == true` and non-empty.
    public var volumeUUID: String?

    public init(
        volumeName: String,
        supportsUUIDs: Bool = false,
        volumeUUID: String? = nil
    ) {
        self.volumeName = volumeName
        self.supportsUUIDs = supportsUUIDs
        self.volumeUUID = volumeUUID
    }
}

/// Pure-Swift `_adisk._tcp.` Time Machine Bonjour/DNS-SD TXT record builder and MAC formatter.
///
/// Wire specification (Apple Time Machine Network Interface Specification; RFC 6763 §6;
/// Netatalk `etc/afpd/afp_mdns.c` / `etc/afpd/afp_avahi.c`):
/// - Service type: `_adisk._tcp.` in domain `local.`
/// - Port: `9` (discard port; `_adisk._tcp.` carries TXT metadata only while actual AFP
///   sessions connect to the companion `_afpovertcp._tcp.` service on port 548 or custom TCP port).
/// - System record: `sys=waMA=<MAC>,adVF=0x100`
///   - `waMA`: 6-byte hardware MAC address (`xx:xx:xx:xx:xx:xx`), or a deterministic
///     locally-administered unicast MAC derived from the server signature when no physical NIC
///     MAC is available.
///   - `adVF=0x100`: AirDisk system-level Time Machine support flag.
/// - Per-volume records (`dk0`, `dk1`, …):
///   - `dk<N>=adVN=<VolumeName>,adVF=0x81` (AFP-only Time Machine target without UUIDs/ACLs), or
///   - `dk<N>=adVN=<VolumeName>,adVF=0xa1[,adVU=<UUID>]` (when AFP UUIDs/ACLs are advertised).
public enum AFPTimeMachineAdvertisement {
    /// DNS-SD service type for Apple AirDisk / Time Machine discovery (RFC 6763).
    public static let serviceType = "_adisk._tcp."

    /// Standard discard port (`9`) used for `_adisk._tcp.` advertisements (Netatalk & Apple Time Capsule).
    public static let port: UInt16 = 9

    /// System-level `adVF` flag in `sys=waMA=...,adVF=0x100` declaring AirDisk / Time Machine support.
    public static let systemFlagTimeMachine: UInt32 = 0x0100

    /// Volume-level `adVF` bit `0x01`: volume supports AFP (`_afpovertcp._tcp.`).
    public static let volumeFlagAFP: UInt32 = 0x0001

    /// Volume-level `adVF` bit `0x02`: volume supports SMB (`_smb._tcp.`) — not set by AfterTalk.
    public static let volumeFlagSMB: UInt32 = 0x0002

    /// Volume-level `adVF` bit `0x20`: volume supports AFP UUIDs/ACLs (`adVU`).
    public static let volumeFlagSupportsUUIDs: UInt32 = 0x0020

    /// Volume-level `adVF` bit `0x80`: volume is a Time Machine backup target.
    public static let volumeFlagTimeMachine: UInt32 = 0x0080

    /// Standard AFP-only Time Machine `adVF` value (`0x80 | 0x01 = 0x81`), matching AfterTalk's
    /// actual `FPGetVolParms` capability flags (no `kSupportsACLs` / AFP UUIDs).
    public static let volumeFlagsAFPOnly: UInt32 = volumeFlagTimeMachine | volumeFlagAFP

    /// AFP Time Machine `adVF` value when AFP UUIDs/ACLs are also advertised (`0x80 | 0x20 | 0x01 = 0xa1`).
    public static let volumeFlagsAFPWithUUIDs: UInt32 = volumeFlagTimeMachine | volumeFlagSupportsUUIDs | volumeFlagAFP

    /// Maximum single TXT key=value entry byte length per RFC 6763 §6.1.
    public static let maxTXTEntryBytes = 255

    /// Compute the `adVF` bitmask for a single ``AFPTimeMachineVolumeTarget``.
    ///
    /// Returns `0x81` (`volumeFlagTimeMachine | volumeFlagAFP`) for standard AFP volumes, or
    /// `0xa1` (`0x81 | volumeFlagSupportsUUIDs`) when `target.supportsUUIDs` is `true`.
    public static func volumeFlags(for target: AFPTimeMachineVolumeTarget) -> UInt32 {
        var flags = volumeFlagsAFPOnly
        if target.supportsUUIDs {
            flags |= volumeFlagSupportsUUIDs
        }
        return flags
    }

    /// Format raw 6-byte Ethernet MAC address into canonical lowercase colon-separated hex
    /// (`xx:xx:xx:xx:xx:xx`) for `sys=waMA=...`. Returns `nil` if `bytes.count != 6`.
    public static func formatMACAddress(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 6 else { return nil }
        return bytes.map { byte in
            let hi = hexDigit(byte >> 4)
            let lo = hexDigit(byte & 0x0F)
            return "\(hi)\(lo)"
        }.joined(separator: ":")
    }

    /// Parse and normalize an explicit MAC address string (accepting `:` or `-` separators
    /// and upper/lowercase hex) into canonical `xx:xx:xx:xx:xx:xx` format.
    /// Returns `nil` if invalid or all-zero.
    public static func normalizeMACAddress(_ raw: String) -> String? {
        let trimmed = trimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        let sep: Character = trimmed.contains(":") ? ":" : "-"
        let parts = trimmed.split(separator: sep, omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        for part in parts {
            guard part.count == 1 || part.count == 2,
                  let val = UInt8(part, radix: 16) else {
                return nil
            }
            bytes.append(val)
        }
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return formatMACAddress(bytes)
    }

    /// Derive a deterministic, locally-administered unicast MAC address (`02:xx:xx:xx:xx:xx`)
    /// from the server name and optional 16-byte server signature.
    ///
    /// Used as a stable `waMA` identifier when no physical Ethernet interface MAC is available
    /// (for example in containers, loopback tests, or WASI). Sets IEEE 802 locally-administered
    /// bit (`0x02`) and clears multicast bit (`0x01`) on octet 0.
    public static func deterministicStableMAC(serverName: String, serverSignature: Data? = nil) -> String {
        // FNV-1a 64-bit hash over serverSignature (if present) + serverName for deterministic 6-byte ID.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        if let sig = serverSignature {
            for b in sig {
                hash ^= UInt64(b)
                hash = hash &* prime
            }
        }
        for b in serverName.utf8 {
            hash ^= UInt64(b)
            hash = hash &* prime
        }
        var bytes: [UInt8] = [
            UInt8((hash >> 40) & 0xFF),
            UInt8((hash >> 32) & 0xFF),
            UInt8((hash >> 24) & 0xFF),
            UInt8((hash >> 16) & 0xFF),
            UInt8((hash >> 8) & 0xFF),
            UInt8(hash & 0xFF),
        ]
        // Guarantee locally-administered unicast MAC (bit 1 set, bit 0 clear).
        bytes[0] = (bytes[0] & 0xFE) | 0x02
        return formatMACAddress(bytes) ?? "02:00:00:00:00:01"
    }

    /// Build an `avahi-publish-service` argv publishing `name` as `serviceType` on `port`.
    ///
    /// `avahi-publish-service` parses its arguments with GNU `getopt_long`, which permutes them and
    /// reads any argument starting with `-` as an option. `--` ends option parsing so the server
    /// name and TXT records are always taken as the positional
    /// `<name> <type> <port> [<txt> ...]` arguments.
    static func avahiPublishArguments(
        name: String,
        serviceType: String,
        port: UInt16,
        txtRecords: [(key: String, value: String)] = []
    ) -> [String] {
        var args = ["--", name, serviceType, "\(port)"]
        for pair in txtRecords {
            args.append("\(pair.key)=\(pair.value)")
        }
        return args
    }

    /// Build ordered `(key, value)` TXT record pairs for `_adisk._tcp.`.
    ///
    /// Returns an empty array when `volumes` is empty (servers with no Time Machine volumes
    /// MUST NOT advertise `_adisk._tcp.`).
    ///
    /// Layout:
    /// - `("sys", "waMA=<mac>,adVF=0x100")`
    /// - `("dk0", "adVN=<name>,adVF=0x81")` (or `0xa1` / `,adVU=<uuid>` when `supportsUUIDs == true`)
    /// - `("dk1", ...)` for each subsequent Time Machine volume in order.
    public static func txtRecords(
        macAddress: String,
        volumes: [AFPTimeMachineVolumeTarget],
        fallbackServerName: String = "AfterTalk",
        fallbackSignature: Data? = nil
    ) -> [(key: String, value: String)] {
        guard !volumes.isEmpty else { return [] }

        let canonicalMAC = normalizeMACAddress(macAddress)
            ?? deterministicStableMAC(serverName: fallbackServerName, serverSignature: fallbackSignature)

        var records: [(key: String, value: String)] = []
        records.reserveCapacity(1 + volumes.count)
        records.append((
            key: "sys",
            value: "waMA=\(canonicalMAC),adVF=0x\(hexLower(systemFlagTimeMachine))"
        ))

        for (index, target) in volumes.enumerated() {
            let key = "dk\(index)"
            let flagsHex = hexLower(volumeFlags(for: target))
            var suffix = ",adVF=0x\(flagsHex)"
            if target.supportsUUIDs, let rawUUID = target.volumeUUID {
                let cleanUUID = sanitizeTXTFieldValue(rawUUID)
                if !cleanUUID.isEmpty {
                    suffix += ",adVU=\(cleanUUID)"
                }
            }
            // RFC 6763 §6.1: total `"key=value"` string must not exceed 255 UTF-8 bytes.
            let prefix = "adVN="
            let overhead = key.utf8.count + 1 + prefix.utf8.count + suffix.utf8.count
            let maxNameBytes = max(1, maxTXTEntryBytes - overhead)
            let safeName = truncateUTF8(sanitizeTXTFieldValue(target.volumeName), maxBytes: maxNameBytes)
            records.append((key: key, value: "\(prefix)\(safeName)\(suffix)"))
        }

        return records
    }

    /// Build a `[String: Data]` TXT dictionary suitable for `NetService.data(fromTXTRecord:)`.
    public static func txtRecordDictionary(
        macAddress: String,
        volumes: [AFPTimeMachineVolumeTarget],
        fallbackServerName: String = "AfterTalk",
        fallbackSignature: Data? = nil
    ) -> [String: Data] {
        let pairs = txtRecords(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: fallbackServerName,
            fallbackSignature: fallbackSignature
        )
        var dict: [String: Data] = [:]
        dict.reserveCapacity(pairs.count)
        for pair in pairs {
            dict[pair.key] = Data(pair.value.utf8)
        }
        return dict
    }

    /// Encode ordered TXT records directly into RFC 6763 §6.1 wire format:
    /// a sequence of length-prefixed `<len:1B><key=value>` character-strings (each <= 255 bytes).
    public static func encodeTXTRecordWireData(
        macAddress: String,
        volumes: [AFPTimeMachineVolumeTarget],
        fallbackServerName: String = "AfterTalk",
        fallbackSignature: Data? = nil
    ) -> Data {
        let pairs = txtRecords(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: fallbackServerName,
            fallbackSignature: fallbackSignature
        )
        var wire = Data()
        for pair in pairs {
            let entry = Array("\(pair.key)=\(pair.value)".utf8.prefix(maxTXTEntryBytes))
            wire.append(UInt8(entry.count))
            wire.append(contentsOf: entry)
        }
        return wire
    }

    #if !os(WASI)
    /// Discover the primary active non-loopback Ethernet MAC address on the host via
    /// `AppleTalkCore`'s shared platform networking (`DarwinPlatformServices` on macOS,
    /// `LinuxPlatformServices` + `/sys/class/net` fallback on Linux), preferring
    /// `preferredInterface`, the default-route interface, or `en0`/`eth0`.
    /// Falls back to ``deterministicStableMAC(serverName:serverSignature:)`` when unavailable.
    public static func resolveHostMACAddress(
        preferredInterface: String? = nil,
        serverName: String,
        serverSignature: Data? = nil
    ) -> String {
        if let detected = detectSystemMACAddress(preferredInterface: preferredInterface) {
            return detected
        }
        return deterministicStableMAC(serverName: serverName, serverSignature: serverSignature)
    }

    private static func detectSystemMACAddress(preferredInterface: String?) -> String? {
        #if os(macOS)
        var orderedInterfaces: [String] = []
        if let preferred = preferredInterface, !preferred.isEmpty {
            orderedInterfaces.append(preferred)
        }
        if let defaultIface = DarwinPlatformServices.defaultRouteInterface(),
           !defaultIface.isEmpty,
           !orderedInterfaces.contains(defaultIface) {
            orderedInterfaces.append(defaultIface)
        }
        if !orderedInterfaces.contains("en0") {
            orderedInterfaces.append("en0")
        }
        for iface in DarwinPlatformServices.activeEthernetInterfaces() where !orderedInterfaces.contains(iface) {
            orderedInterfaces.append(iface)
        }
        for iface in orderedInterfaces {
            if let bytes = try? DarwinPlatformServices.macAddress(for: iface),
               bytes.contains(where: { $0 != 0 }),
               let formatted = formatMACAddress(bytes) {
                return formatted
            }
        }
        return nil
        #elseif os(Linux)
        var orderedInterfaces: [String] = []
        if let preferred = preferredInterface, !preferred.isEmpty {
            orderedInterfaces.append(preferred)
        }
        if let defaultIface = LinuxPlatformServices.defaultRouteInterface(),
           !defaultIface.isEmpty,
           !orderedInterfaces.contains(defaultIface) {
            orderedInterfaces.append(defaultIface)
        }
        if !orderedInterfaces.contains("eth0") {
            orderedInterfaces.append("eth0")
        }
        for iface in LinuxPlatformServices.activeEthernetInterfaces() where !orderedInterfaces.contains(iface) {
            orderedInterfaces.append(iface)
        }
        for iface in orderedInterfaces where iface != "lo" {
            if let bytes = try? LinuxPlatformServices.macAddress(for: iface),
               bytes.contains(where: { $0 != 0 }),
               let formatted = formatMACAddress(bytes) {
                return formatted
            }
        }
        // Fallback: scan /sys/class/net for any non-loopback interface with a non-zero MAC.
        let sysNetRoot = "/sys/class/net"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: sysNetRoot) else {
            return nil
        }
        for ifName in entries.sorted() where ifName != "lo" {
            let addrPath = "\(sysNetRoot)/\(ifName)/address"
            if let rawAddr = try? String(contentsOfFile: addrPath, encoding: .utf8),
               let mac = normalizeMACAddress(rawAddr) {
                return mac
            }
        }
        return nil
        #else
        _ = preferredInterface
        return nil
        #endif
    }
    #endif

    // MARK: - Private Formatting Helpers

    private static func hexDigit(_ nibble: UInt8) -> Character {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
        return digits[Int(nibble & 0x0F)]
    }

    private static func hexLower(_ value: UInt32) -> String {
        if value == 0 { return "0" }
        var v = value
        var chars: [Character] = []
        while v > 0 {
            chars.append(hexDigit(UInt8(v & 0x0F)))
            v >>= 4
        }
        return String(chars.reversed())
    }

    private static func sanitizeTXTFieldValue(_ raw: String) -> String {
        // Strip commas and ASCII control characters so Apple's comma-delimited `_adisk._tcp`
        // TXT parser cannot misinterpret volume names as extra key=value pairs.
        let cleaned = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && scalar != ","
        }
        return trimWhitespace(String(String.UnicodeScalarView(cleaned)))
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> String {
        var result = ""
        var byteCount = 0
        for ch in string {
            let len = ch.utf8.count
            if byteCount + len > maxBytes { break }
            result.append(ch)
            byteCount += len
        }
        return result
    }

    private static func trimWhitespace(_ value: String) -> String {
        let trimmed = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(trimmed))
    }
}

// MARK: - Linux mDNS / Avahi Best-Effort Advertiser

#if os(Linux)
/// Best-effort Linux Avahi (`avahi-publish-service`) advertiser for `_afpovertcp._tcp` and
/// `_adisk._tcp` when `enableTCP && enableBonjour` is enabled on Linux.
///
/// Spawns `avahi-publish-service` on a dedicated non-cooperative serial `DispatchQueue` only if
/// the binary is installed; silently no-ops on hosts without Avahi (e.g. minimal containers/CI).
/// All `Process` instances are created, stored, and terminated exclusively on `queue` to satisfy
/// Swift 6.2 strict region isolation (`#RegionIsolation`).
final class LinuxAvahiAdvertiser: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.avahi")
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.avahi", qos: .utility)
    private let lock = PlatformLock()
    private var afpProcess: Process?
    private var adiskProcess: Process?
    private var serviceName: String = ""

    func start(
        name: String,
        port: UInt16,
        timeMachineVolumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        endOnQueue()
        guard let binary = Self.findAvahiPublishBinary() else {
            logger.debug("avahi-publish-service not found; skipping Linux mDNS advertisement")
            return
        }
        lock.withLock {
            self.serviceName = name
        }
        queue.async { [weak self] in
            guard let self else { return }
            let proc = Self.spawn(
                binary: binary,
                arguments: AFPTimeMachineAdvertisement.avahiPublishArguments(
                    name: name,
                    serviceType: "_afpovertcp._tcp",
                    port: port
                )
            )
            self.afpProcess = proc
            if proc != nil {
                self.logger.info("Advertising Avahi _afpovertcp._tcp '\(name)' on port \(port)")
            }
            self.publishAdiskOnQueue(binary: binary, name: name, volumes: timeMachineVolumes, macAddress: macAddress)
        }
    }

    func updateTimeMachineVolumes(
        _ volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        guard let binary = Self.findAvahiPublishBinary() else { return }
        let name = lock.withLock { serviceName }
        guard !name.isEmpty else { return }
        queue.async { [weak self] in
            self?.publishAdiskOnQueue(binary: binary, name: name, volumes: volumes, macAddress: macAddress)
        }
    }

    /// Ends the advertisement. Returns once both programs were told to end, so that they don't
    /// outlive a server program that exits right after.
    func stop() async {
        await withCheckedContinuation { continuation in
            endOnQueue { continuation.resume() }
        }
    }

    /// The block holds `self`: the server lets go of the advertiser as soon as it has stopped it,
    /// and the programs would stay behind if nobody were left to end them.
    private func endOnQueue(then completion: @escaping @Sendable () -> Void = {}) {
        lock.withLock {
            serviceName = ""
        }
        queue.async {
            if let afp = self.afpProcess {
                self.afpProcess = nil
                Self.end(afp)
            }
            if let adisk = self.adiskProcess {
                self.adiskProcess = nil
                Self.end(adisk)
            }
            completion()
        }
    }

    /// SIGKILL, as the program inherits an ignored SIGTERM from `aft`, which handles that signal itself. The Avahi
    /// daemon withdraws the service when its publisher disconnects.
    private static func end(_ process: Process) {
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
    }

    private func publishAdiskOnQueue(
        binary: String,
        name: String,
        volumes: [AFPTimeMachineVolumeTarget],
        macAddress: String
    ) {
        if let old = adiskProcess {
            adiskProcess = nil
            Self.end(old)
        }

        let txtPairs = AFPTimeMachineAdvertisement.txtRecords(
            macAddress: macAddress,
            volumes: volumes,
            fallbackServerName: name
        )
        guard !txtPairs.isEmpty else { return }

        let args = AFPTimeMachineAdvertisement.avahiPublishArguments(
            name: name,
            serviceType: "_adisk._tcp",
            port: AFPTimeMachineAdvertisement.port,
            txtRecords: txtPairs
        )
        let proc = Self.spawn(binary: binary, arguments: args)
        adiskProcess = proc
        if proc != nil {
            logger.info("Advertising Avahi _adisk._tcp '\(name)' (\(volumes.count) Time Machine volume(s))")
        }
    }

    private static func findAvahiPublishBinary() -> String? {
        for path in ["/usr/bin/avahi-publish-service", "/usr/local/bin/avahi-publish-service"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func spawn(binary: String, arguments: [String]) -> Process? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            return proc
        } catch {
            return nil
        }
    }
}
#endif
