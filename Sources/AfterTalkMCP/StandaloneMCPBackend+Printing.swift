// StandaloneMCPBackend+Printing.swift
// AfterTalkMCP
//
// Classic AppleTalk printing client (`print_printers`, `print_send`) across all 5
// classic printer families (LaserWriter, ImageWriter II, ImageWriter LQ, HP DeskWriter,
// and Color StyleWriter / GrayShare ADSP), plus CUPS printer listing.

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AfterTalkClient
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

        return try await withClient(transport: transport, replySocket: 0x22) { client in
            if let target = printer, !target.isEmpty {
                let resolved = try await PAPPrinterResolver.resolve(
                    target: target,
                    zone: effectiveZone,
                    nbpTypes: nbpTypes,
                    io: client.io,
                    localAddress: client.address,
                    replySocket: client.socket,
                    router: client.router
                )
                let family = ClassicPrinterType.from(nbpType: resolved.nbpType)
                let status: String?
                if queryStatus, let driver = try? PrinterDrivers.driver(forPrinter: resolved.nbpType) {
                    status = try? await driver.status(of: resolved.address, over: PrinterLink(client, object: resolved.name)).text
                } else {
                    status = nil
                }
                let hwIcon = VintageHardwareIconCatalog.hardwareIconForPrinter(
                    nbpTypes: [resolved.nbpType],
                    displayName: resolved.name
                )
                return .object([
                    "printer": .object([
                        "name": .string(resolved.name),
                        "type": .string(resolved.nbpType),
                        "family": family.map { .string($0.rawValue) } ?? .null,
                        "hardware_icon": .string(hwIcon.rawValue),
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
                let tuples = try await client.lookUp(type: pType, zone: effectiveZone)
                for tuple in tuples {
                    let dedupKey = "\(tuple.object)|\(tuple.type)|\(tuple.network).\(tuple.node).\(tuple.socket)"
                    guard seenKeys.insert(dedupKey).inserted else { continue }
                    let sls = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    let family = ClassicPrinterType.from(nbpType: tuple.type)
                    let status: String?
                    if queryStatus, let driver = try? PrinterDrivers.driver(forPrinter: tuple.type) {
                        status = try? await driver.status(of: sls, over: PrinterLink(client, object: tuple.object)).text
                    } else {
                        status = nil
                    }
                    let hwIcon = VintageHardwareIconCatalog.hardwareIconForPrinter(
                        nbpTypes: [tuple.type],
                        displayName: tuple.object
                    )
                    results.append(.object([
                        "name": .string(tuple.object),
                        "type": .string(tuple.type),
                        "family": family.map { .string($0.rawValue) } ?? .null,
                        "hardware_icon": .string(hwIcon.rawValue),
                        "transport": .string(family?.transport.rawValue ?? "pap"),
                        "zone": .string(tuple.zone),
                        "address": .string("\(sls.network).\(sls.node).\(sls.socket)"),
                        "status": status.map { .string($0) } ?? .null,
                    ]))
                }
            }
            let cupsPrinters = await PrintOutputBackend.listCUPSPrintersAsync()
            return .object([
                "count": .int(results.count),
                "printers": .array(results),
                "cups_printers": .array(cupsPrinters.map { .string($0) }),
            ])
        }
    }

    /// What `print_send` was asked to print.
    enum PrintJobSource: Sendable {
        case postScript(String)
        case text(String)
        /// A host file, already checked against the allowed folders.
        case file(String)
    }

    /// Converts `source` to the language that printers of `family` understand.
    static func preparePrintJob(_ source: PrintJobSource, for family: ClassicPrinterType, color: Bool) async throws -> Data {
        let driver = try PrinterDrivers.driver(for: family)
        switch source {
        case .postScript(let program):
            guard family == .laserWriter else {
                throw AfterTalkMCPError.invalidArgument(
                    "The printer is \(family.displayName), which does not understand PostScript. Use 'text_content' or 'local_path'."
                )
            }
            return Data(program.utf8)
        case .text(let text):
            let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("text.txt", isDirectory: false)
            try Data(text.utf8).write(to: file)
            return try await driver.makeJob(from: file, for: family, color: color)
        case .file(let path):
            return try await driver.makeJob(from: URL(fileURLWithPath: path), for: family, color: color)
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
        let requestedFamily = try printerType.map { token in
            guard let family = ClassicPrinterType.from(cliToken: token) else {
                throw AfterTalkMCPError.invalidArgument(
                    "Unknown printer type '\(token)'. Expected laserwriter, imagewriter, lq, deskwriter, stylewriter, epson, sc880, bjc4550, csw4500, csw6500, or lw300."
                )
            }
            return family
        }
        let source: PrintJobSource
        if let ps = postscriptContent {
            source = .postScript(ps)
        } else if let txt = textContent {
            source = .text(txt)
        } else if let path = localPath {
            source = .file(try resolveLocalPath(path))
        } else {
            throw AfterTalkMCPError.invalidArgument("Provide 'local_path', 'text_content', or 'postscript_content'.")
        }

        let nbpTypes = requestedFamily?.allNBPTypes ?? ClassicPrinterType.allSupportedNBPTypes

        return try await withClient(transport: transport, replySocket: 0x22) { client in
            let resolved = try await PAPPrinterResolver.resolve(
                target: printer,
                zone: zone ?? "*",
                nbpTypes: nbpTypes,
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router
            )
            // Each family has its own printer language, so the job can only be made once the printer is known.
            let targetFamily = requestedFamily ?? ClassicPrinterType.from(nbpType: resolved.nbpType) ?? .laserWriter
            let payload = try await Self.preparePrintJob(source, for: targetFamily, color: color)
            try await PrinterDrivers.driver(for: targetFamily).send(
                payload, to: resolved.address, over: PrinterLink(client, object: resolved.name), status: nil, progress: nil
            )
            return .object([
                "printer": .string(resolved.name),
                "printer_type": .string(targetFamily.rawValue),
                "color": .bool(color),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "bytes_sent": .int(payload.count),
                "completed": .bool(true),
            ])
        }
    }

    public func laserWriterUtility(
        printer: String,
        action: String,
        params: [String: Value]?,
        transport: TransportSpec?,
        zone: String?
    ) async throws -> Value {
        let lowerAction = action.lowercased()
        let password = try MCPArgument.uint32(params?["password"]?.intValue, name: "params.password", default: 0)

        // Validate local inputs before opening AppleTalk transport.
        var preparedFont: ConvertedPostScriptFont?
        var fontDest: PostScriptFontDestination = .ram
        if lowerAction == "rename" {
            guard let newName = params?["new_name"]?.stringValue else {
                throw AfterTalkMCPError.invalidArgument("rename requires params.new_name.")
            }
            _ = try LaserWriterPostScriptBuilder.validateNBPPrinterName(newName)
        } else if lowerAction == "download_font" {
            guard let rawPath = params?["local_path"]?.stringValue, !rawPath.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("download_font requires params.local_path.")
            }
            if let destStr = params?["destination"]?.stringValue?.lowercased() {
                guard let parsed = PostScriptFontDestination(rawValue: destStr) else {
                    throw AfterTalkMCPError.invalidArgument("Unknown font destination '\(destStr)'. Expected 'ram' or 'disk'.")
                }
                fontDest = parsed
            }
            let expanded = try resolveLocalPath(rawPath)
            preparedFont = try PostScriptFontConverter.convertFile(at: URL(fileURLWithPath: expanded))
        } else if lowerAction == "exec" {
            guard let ps = params?["postscript"]?.stringValue, !ps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AfterTalkMCPError.invalidArgument("exec requires non-empty params.postscript.")
            }
        }


        return try await withClient(transport: transport, replySocket: 0x22) { client in
            let resolved = try await PAPPrinterResolver.resolve(
                target: printer,
                zone: zone ?? "*",
                nbpTypes: [PAPConstants.nbpType],
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router
            )
            let pap = PAPClient(io: client.io, localSocket: client.socket)
            let utility = LaserWriterUtility(client: pap, sls: resolved.address)
            let addressStr = "\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"

            let resultValue: Value
            switch lowerAction {
            case "info":
                let diag = try await utility.queryDiagnostics()
                resultValue = .object([
                    "printer": .string(resolved.name),
                    "address": .string(addressStr),
                    "diagnostics": MCPValueCodec.encodeValue(diag),
                ])

            case "fonts":
                let fonts = try await utility.listFonts()
                resultValue = .object([
                    "printer": .string(resolved.name),
                    "address": .string(addressStr),
                    "count": .int(fonts.count),
                    "fonts": .array(fonts.map { .string($0) }),
                ])

            case "startup_page":
                if let enabled = params?["enabled"]?.boolValue {
                    let confirmed = try await utility.setStartupPage(enabled: enabled, password: password)
                    resultValue = .object([
                        "printer": .string(resolved.name),
                        "address": .string(addressStr),
                        "do_start_page": .bool(confirmed),
                        "updated": .bool(true),
                    ])
                } else {
                    let current = try await utility.queryStartupPage()
                    resultValue = .object([
                        "printer": .string(resolved.name),
                        "address": .string(addressStr),
                        "do_start_page": current.map { .bool($0) } ?? .null,
                        "updated": .bool(false),
                    ])
                }

            case "rename":
                let newName = params?["new_name"]?.stringValue ?? ""
                try await utility.renamePrinter(to: newName, password: password)
                resultValue = .object([
                    "old_name": .string(resolved.name),
                    "new_name": .string(newName),
                    "address": .string(addressStr),
                    "renamed": .bool(true),
                ])

            case "download_font":
                guard let font = preparedFont else {
                    throw AfterTalkMCPError.invalidArgument("Failed to prepare font payload.")
                }
                let exec = try await utility.downloadFont(font, destination: fontDest, password: password)
                resultValue = .object([
                    "printer": .string(resolved.name),
                    "address": .string(addressStr),
                    "font_name": font.fontName.map { .string($0) } ?? .null,
                    "source_format": .string(font.sourceFormat.rawValue),
                    "destination": .string(fontDest.rawValue),
                    "bytes_sent": .int(font.byteCount),
                    "stdout": .string(exec.stdout),
                    "stderr": .string(exec.stderr),
                    "completed": .bool(true),
                ])

            case "exec":
                let ps = params?["postscript"]?.stringValue ?? ""
                let exec = try await utility.execute(ps)
                resultValue = .object([
                    "printer": .string(resolved.name),
                    "address": .string(addressStr),
                    "stdout": .string(exec.stdout),
                    "stderr": .string(exec.stderr),
                    "has_postscript_error": .bool(exec.hasPostScriptError),
                ])

            default:
                throw AfterTalkMCPError.invalidArgument(
                    "Unknown print_utility action '\(action)'. Expected: info, fonts, startup_page, rename, download_font, exec."
                )
            }

            return resultValue
        }
    }
}
#endif
import AFPSession
