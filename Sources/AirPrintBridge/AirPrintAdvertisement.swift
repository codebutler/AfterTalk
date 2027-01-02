// AirPrintAdvertisement.swift
// AirPrintBridge
//
// Pure-Swift AirPrint / IPP Everywhere DNS-SD TXT record builder (RFC 6763 §6,
// Apple Bonjour Printing Specification v1.2.1, PWG 5100.14 §4.2) and cross-platform
// Bonjour (`DNSServiceRegister` on macOS, `avahi-publish-service` on Linux) advertiser
// publishing `_ipp._tcp` with the mandatory `_universal._sub._ipp._tcp` AirPrint subtype.
//
// Authoritative specifications:
// - RFC 6763: DNS-Based Service Discovery, §6.1–§6.5 (TXT record length-prefixed wire format,
//   <= 255 UTF-8 bytes per `key=value` entry) & §7.1 (Service Subtypes `_universal._sub._ipp._tcp`).
// - Apple Bonjour Printing Specification v1.2.1 & Apple AirPrint Specification:
//   - Service type: `_ipp._tcp`, subtype `_universal` (`_universal._sub._ipp._tcp`)
//   - Required TXT keys: `txtvers=1`, `qtotal=1`, `rp=printers/<slug>`, `ty=...`,
//     `pdl=application/pdf,image/urf,image/pwg-raster,image/jpeg,application/postscript,text/plain`,
//     `URF=V1.4,CP1,W8[,SRGB24],RS300,DM1`, `Color=T|F`, `Duplex=F`, `UUID=...`, `adminurl=...`
// - PWG 5100.14 (IPP Everywhere) §4.2: DNS-SD TXT record alignment with IPP attributes.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
import Logging
#if canImport(dnssd)
import dnssd
#elseif os(macOS)
import Darwin
#endif
#endif
import PAPProtocol

// MARK: - Pure-Swift AirPrint DNS-SD TXT Record Builder

/// Builds the record that tells iPhones, iPads and Macs what a shared printer can do.
///
/// It is a DNS-SD TXT record (RFC 6763 §6, Apple Bonjour Printing Specification v1.2.1, PWG 5100.14 §4.2).
public enum AirPrintAdvertisement {
    /// Primary DNS-SD service type for IPP over HTTP (RFC 8010 / RFC 6763).
    public static let serviceType = "_ipp._tcp"
    /// Mandatory AirPrint subtype queried by iOS, iPadOS, and macOS (RFC 6763 §7.1).
    public static let airPrintSubtype = "_universal._sub._ipp._tcp"
    /// Combined registration type passed to `DNSServiceRegister` (`_ipp._tcp,_universal`).
    public static let dnsSDRegType = "_ipp._tcp,_universal"
    /// Maximum byte length of a single RFC 6763 §6.1 TXT character-string entry.
    public static let maxTXTEntryBytes = 255

    /// Supported MIME Page Description Languages advertised in Bonjour `pdl=` and IPP
    /// `document-format-supported` (PWG 5100.14 §5.2 requires `image/pwg-raster`, `image/jpeg`,
    /// and `application/pdf`; Apple AirPrint additionally requires `image/urf`).
    ///
    /// JPEG is listed only where it can be decoded; elsewhere clients convert their photos to URF.
    public static let supportedPDLs: [String] =
        ["application/pdf", "image/urf", "image/pwg-raster"]
        + (AirPrintJobRenderer.canDecodeJPEG ? ["image/jpeg"] : [])
        + ["application/postscript", "text/plain"]

    /// Build the Apple URF capability keyword list (`URF=` TXT value and IPP `urf-supported`)
    /// for a bridged printer.
    ///
    /// - `V1.4`: Apple URF specification version 1.4
    /// - `CP1`: Maximum 1 copy handled natively (client handles multi-copy collation or IPP copies)
    /// - `W8`: 8-bit sGray monochrome raster supported
    /// - `SRGB24`: 24-bit sRGB color raster supported (included when `colorSupported == true`)
    /// - `RS300`: 300 DPI rendering resolution
    /// - `DM1`: Normal simplex (no duplex)
    public static func urfCapabilities(colorSupported: Bool) -> [String] {
        var tokens = ["V1.4", "CP1", "W8"]
        if colorSupported {
            tokens.append("SRGB24")
        }
        tokens.append(contentsOf: ["RS300", "DM1"])
        return tokens
    }

    /// Build ordered `(key, value)` DNS-SD TXT record pairs for a bridged AppleTalk printer.
    ///
    /// Every entry is sanitized and clamped to `<= 255` UTF-8 bytes per RFC 6763 §6.1.
    public static func txtRecords(
        for printer: AirPrintBridgedPrinterConfig,
        host: String,
        port: UInt16
    ) -> [(key: String, value: String)] {
        let urfValue = urfCapabilities(colorSupported: printer.colorSupported).joined(separator: ",")
        let pdlValue = supportedPDLs.joined(separator: ",")
        let makeAndModel = "Apple \(printer.printerType.displayName) (AfterTalk Bridge)"
        let noteValue: String = {
            if !printer.address.isEmpty {
                return "AppleTalk \(printer.address) (Zone \(printer.zone))"
            }
            return "AppleTalk \(printer.appleTalkTarget) (Zone \(printer.zone))"
        }()
        let adminURL = "http://\(host):\(port)/\(printer.resourcePath)"

        let rawPairs: [(String, String)] = [
            ("txtvers", "1"),
            ("qtotal", "1"),
            ("rp", printer.resourcePath),
            ("ty", printer.displayName),
            ("product", "(\(makeAndModel))"),
            ("note", noteValue),
            ("pdl", pdlValue),
            ("URF", urfValue),
            ("Color", printer.colorSupported ? "T" : "F"),
            ("Duplex", "F"),
            ("Copies", "T"),
            ("Binary", "T"),
            ("Transparent", "T"),
            ("UUID", printer.deterministicUUID),
            ("adminurl", adminURL),
            ("priority", "50"),
        ]

        return rawPairs.map { key, rawValue in
            let cleanVal = sanitizeTXTValue(rawValue)
            let maxValBytes = max(0, maxTXTEntryBytes - key.utf8.count - 1)
            return (key: key, value: truncateUTF8(cleanVal, maxBytes: maxValBytes))
        }
    }

    /// Build the `avahi-publish-service` argv that advertises `printer` on Linux.
    ///
    /// `avahi-publish-service` parses its arguments with GNU `getopt_long`, which permutes them and
    /// reads any argument starting with `-` as an option. The display name comes from NBP discovery
    /// on the LAN, so all options come first and `--` ends option parsing before the positional
    /// `<name> <type> <port> [<txt> ...]` arguments.
    public static func avahiPublishArguments(
        for printer: AirPrintBridgedPrinterConfig,
        host: String,
        port: UInt16
    ) -> [String] {
        var args = [
            "--subtype=\(airPrintSubtype)",
            "--",
            printer.displayName,
            serviceType,
            "\(port)",
        ]
        for pair in txtRecords(for: printer, host: host, port: port) {
            args.append("\(pair.key)=\(pair.value)")
        }
        return args
    }

    /// Encode TXT records for `printer` directly into RFC 6763 §6.1 wire format
    /// (sequence of `<len:1B><key=value>` character-strings).
    public static func encodeTXTRecordWireData(
        for printer: AirPrintBridgedPrinterConfig,
        host: String,
        port: UInt16
    ) -> Data {
        let pairs = txtRecords(for: printer, host: host, port: port)
        var wire = Data()
        for pair in pairs {
            let entry = Array("\(pair.key)=\(pair.value)".utf8.prefix(maxTXTEntryBytes))
            wire.append(UInt8(entry.count))
            wire.append(contentsOf: entry)
        }
        return wire
    }

    private static func sanitizeTXTValue(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> String {
        var result = ""
        var count = 0
        for ch in string {
            let len = ch.utf8.count
            if count + len > maxBytes { break }
            result.append(ch)
            count += len
        }
        return result
    }
}

// MARK: - Cross-Platform Bonjour / Avahi Advertiser

#if !os(WASI)

/// Announces the shared printers on the local network, so that they show up in print dialogs.
///
/// Each one is published as `_ipp._tcp` with the subtype `_universal._sub._ipp._tcp`.
///
/// - **macOS**: Registers directly via Darwin `DNSServiceRegister` (`_ipp._tcp,_universal`)
///   dispatched on a dedicated non-cooperative serial `DispatchQueue` via
///   `DNSServiceSetDispatchQueue`, so it works reliably in both GUI apps and headless CLI/MCP
///   processes without requiring `RunLoop.main`.
/// - **Linux**: Spawns `avahi-publish-service --subtype=_universal._sub._ipp._tcp` on a
///   dedicated serial `DispatchQueue` when Avahi is installed, silently no-oping otherwise.
///
/// `@unchecked` because its variables hold C pointers or processes, and only `queue` touches them.
@safe
public final class AirPrintBonjourAdvertiser: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.airprint.bonjour")
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.airprint.bonjour", qos: .utility)
    /// Set on ``queue`` only.
    private let isOnQueue = DispatchSpecificKey<Bool>()

    #if os(macOS)
    private var serviceRefs: [DNSServiceRef] = unsafe []
    #elseif os(Linux)
    private var avahiProcesses: [Process] = []
    #endif

    public init() {
        queue.setSpecific(key: isOnQueue, value: true)
    }

    /// The last reference can go away on the queue itself, at the end of ``stop()``. Waiting for the
    /// queue there would end the process.
    deinit {
        if DispatchQueue.getSpecific(key: isOnQueue) == true {
            teardownOnQueue()
        } else {
            queue.sync { teardownOnQueue() }
        }
    }

    /// Start advertising all enabled `printers` at `port` (using `host` in `adminurl=`).
    public func start(printers: [AirPrintBridgedPrinterConfig], host: String, port: UInt16) {
        let enabledPrinters = printers.filter(\.enabled)
        queue.async { [self] in
            self.teardownOnQueue()
            guard !enabledPrinters.isEmpty, port > 0 else { return }

            #if os(macOS)
            unsafe self.registerMacOSServicesOnQueue(printers: enabledPrinters, host: host, port: port)
            #elseif os(Linux)
            self.registerLinuxAvahiOnQueue(printers: enabledPrinters, host: host, port: port)
            #endif
        }
    }

    /// Stop all active Bonjour / Avahi advertisements asynchronously on the advertiser's serial queue.
    public func stop() {
        queue.async { [self] in
            self.teardownOnQueue()
        }
    }

    private func teardownOnQueue() {
        #if os(macOS)
        unsafe deallocateMacOSServices()
        #elseif os(Linux)
        for proc in avahiProcesses {
            // Not SIGTERM: `aft` ignores that to shut down in order, and programs that it starts inherit this.
            // Avahi withdraws the service when the publisher's connection ends.
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        avahiProcesses.removeAll()
        #endif
    }

    #if os(macOS)
    @unsafe
    private func deallocateMacOSServices() {
        let refs = unsafe serviceRefs
        unsafe serviceRefs = []
        let count = unsafe refs.count
        for idx in 0..<count {
            unsafe DNSServiceRefDeallocate(refs[idx])
        }
    }

    @unsafe
    private func registerMacOSServicesOnQueue(
        printers: [AirPrintBridgedPrinterConfig],
        host: String,
        port: UInt16
    ) {
        for printer in printers {
            let txtWire = AirPrintAdvertisement.encodeTXTRecordWireData(
                for: printer,
                host: host,
                port: port
            )
            var ref: DNSServiceRef?
            let err: DNSServiceErrorType = unsafe txtWire.withUnsafeBytes { rawBuf in
                unsafe DNSServiceRegister(
                    &ref,
                    0, // flags
                    0, // kDNSServiceInterfaceIndexAny
                    printer.displayName,
                    AirPrintAdvertisement.dnsSDRegType, // "_ipp._tcp,_universal"
                    nil, // default domain ("local.")
                    nil, // default host
                    port.bigEndian,
                    UInt16(clamping: rawBuf.count),
                    rawBuf.baseAddress,
                    nil, // no callback required for registration lifecycle
                    nil
                )
            }

            if err == kDNSServiceErr_NoError, let activeRef = unsafe ref {
                let qErr = unsafe DNSServiceSetDispatchQueue(activeRef, queue)
                if qErr == kDNSServiceErr_NoError {
                    unsafe serviceRefs.append(activeRef)
                    logger.info("Advertising AirPrint '\(printer.displayName)' (_ipp._tcp,_universal) on port \(port) at /\(printer.resourcePath)")
                } else {
                    unsafe DNSServiceRefDeallocate(activeRef)
                    logger.warning("DNSServiceSetDispatchQueue failed for '\(printer.displayName)': \(qErr)")
                }
            } else {
                logger.warning("DNSServiceRegister failed for '\(printer.displayName)': \(err)")
            }
        }
    }
    #endif

    #if os(Linux)
    private func registerLinuxAvahiOnQueue(
        printers: [AirPrintBridgedPrinterConfig],
        host: String,
        port: UInt16
    ) {
        guard let binary = Self.findAvahiPublishBinary() else {
            logger.debug("avahi-publish-service not found; skipping Linux AirPrint mDNS advertisement")
            return
        }
        for printer in printers {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = AirPrintAdvertisement.avahiPublishArguments(for: printer, host: host, port: port)
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                avahiProcesses.append(proc)
                logger.info("Advertising Avahi AirPrint '\(printer.displayName)' on port \(port)")
            } catch {
                logger.warning("Failed to launch avahi-publish-service for '\(printer.displayName)': \(error)")
            }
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
    #endif
}
#endif
