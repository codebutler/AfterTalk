// PrintUtilityCommand.swift
// AfterTalkCLI
//
// `aft print utility` subcommands for LaserWriter Utility administration over AppleTalk PAP:
// - `aft print utility info`
// - `aft print utility fonts`
// - `aft print utility startup-page [--enable | --disable]`
// - `aft print utility rename <new-name>`
// - `aft print utility download-font <path> [--destination ram|disk]`
// - `aft print utility exec [<postscript>]` (one-shot or interactive PostScript REPL)

import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AppleTalkCore
import PAPProtocol
import Shared
import Utilities

extension PrintCommand {
    struct Utility: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "utility",
            abstract: "LaserWriter Utility over PAP (diagnostics, fonts, startup page, rename, font downloader, PostScript console)",
            subcommands: [
                Info.self,
                Fonts.self,
                StartupPage.self,
                Rename.self,
                DownloadFont.self,
                Exec.self,
            ]
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: [.short, .long], help: "Printer name (NBP object or object:Type) or AppleTalk address (net.node.socket)")
        var printer: String?

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "PostScript exitserver password (default: 0)")
        var password: UInt32 = 0

        /// Resolve target printer using either `--printer` or an optional positional argument,
        /// open the configured AppleTalk datagram I/O, and invoke `body` with a ready `LaserWriterUtility`.
        func withUtility<T>(
            positionalPrinter: String? = nil,
            _ body: (LaserWriterUtility, String, AppleTalkAddress) async throws -> T
        ) async throws -> T {
            parent.root.globalOptions.configureLogging()

            let rawTarget = printer ?? positionalPrinter
            guard let target = rawTarget?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
                throw ValidationError("Specify a target printer with --printer <name-or-address>.")
            }

            let replySocket: UInt8 = 0x22
            let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)
            do {
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                let (name, sls, _) = try await PrintCommand.resolvePrinter(
                    target: target,
                    explicitType: .laserWriter,
                    zone: zone,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )

                let client = PAPClient(io: io, localSocket: replySocket)
                let utility = LaserWriterUtility(client: client, sls: sls)
                let result = try await body(utility, name, sls)
                await io.close()
                return result
            } catch {
                await io.close()
                throw error
            }
        }

        // MARK: - aft print utility info

        struct Info: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "info",
                abstract: "Query PostScript printer diagnostics (product, PS version, page count, VM RAM, startup page, PAP status)"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "Optional printer name or net.node.socket (alternative to --printer)")
            var target: String?

            @Flag(name: .long, help: "Output diagnostics as JSON")
            var json: Bool = false

            func run() async throws {
                try await utility.withUtility(positionalPrinter: target) { lw, name, sls in
                    let diag = try await lw.queryDiagnostics()
                    if json {
                        let enc = JSONEncoder()
                        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                        let data = try enc.encode(diag)
                        print(String(decoding: data, as: UTF8.self))
                        return
                    }

                    let displayName = (diag.printerName?.isEmpty == false) ? diag.printerName! : name
                    print("Printer:       \(displayName.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket))")
                    print("Product:       \((diag.product ?? "Unknown").sanitizedForDisplay())")
                    print("PostScript:    \(diag.formattedPostScriptVersion.sanitizedForDisplay())")
                    if let pages = diag.pageCount {
                        print("Page Count:    \(pages)")
                    } else {
                        print("Page Count:    Unavailable")
                    }
                    if let free = diag.vmFreeBytes, let total = diag.vmTotalBytes {
                        print("VM Memory:     \(SizeFormatter.formatLong(Int64(free))) free / \(SizeFormatter.formatLong(Int64(total))) total")
                    } else if let total = diag.vmTotalBytes {
                        print("VM Memory:     \(SizeFormatter.formatLong(Int64(total))) total")
                    } else {
                        print("VM Memory:     Unavailable")
                    }
                    if let startPage = diag.doStartPage {
                        print("Startup Page:  \(startPage ? "Enabled" : "Disabled")")
                    } else {
                        print("Startup Page:  Unknown")
                    }
                    let statusText = diag.papStatus.isEmpty ? "(unavailable)" : diag.papStatus.sanitizedForDisplay()
                    print("PAP Status:    \(statusText)")
                }
            }
        }

        // MARK: - aft print utility fonts

        struct Fonts: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "fonts",
                abstract: "List installed ROM, RAM, and disk PostScript fonts on the printer"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "Optional printer name or net.node.socket (alternative to --printer)")
            var target: String?

            @Flag(name: .long, help: "Output font list as JSON")
            var json: Bool = false

            func run() async throws {
                try await utility.withUtility(positionalPrinter: target) { lw, name, _ in
                    let fonts = try await lw.listFonts()
                    if json {
                        let enc = JSONEncoder()
                        enc.outputFormatting = [.prettyPrinted]
                        let data = try enc.encode(fonts)
                        print(String(decoding: data, as: UTF8.self))
                        return
                    }
                    if fonts.isEmpty {
                        print("No fonts reported by \(name.sanitizedForDisplay()).")
                        return
                    }
                    print("\(fonts.count) installed font(s) on \(name.sanitizedForDisplay()):")
                    for font in fonts {
                        print("  \(font.sanitizedForDisplay())")
                    }
                }
            }
        }

        // MARK: - aft print utility startup-page

        struct StartupPage: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "startup-page",
                abstract: "Query or toggle the printer's power-on startup page (statusdict/dostartpage)"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "Optional printer name or net.node.socket (alternative to --printer)")
            var target: String?

            @Flag(name: .long, help: "Enable printing the startup page on power-up")
            var enable: Bool = false

            @Flag(name: .long, help: "Disable printing the startup page on power-up")
            var disable: Bool = false

            func run() async throws {
                if enable && disable {
                    throw ValidationError("Pass either --enable or --disable, not both.")
                }

                try await utility.withUtility(positionalPrinter: target) { lw, name, _ in
                    if !enable && !disable {
                        if let current = try await lw.queryStartupPage() {
                            print("Startup page on \(name.sanitizedForDisplay()): \(current ? "Enabled" : "Disabled")")
                        } else {
                            print("Startup page setting is unavailable on \(name.sanitizedForDisplay()).")
                        }
                    } else {
                        let desired = enable
                        let confirmed = try await lw.setStartupPage(enabled: desired, password: utility.password)
                        print("Startup page on \(name.sanitizedForDisplay()) set to: \(confirmed ? "Enabled" : "Disabled")")
                    }
                }
            }
        }

        // MARK: - aft print utility rename

        struct Rename: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "rename",
                abstract: "Rename an AppleTalk PostScript printer (statusdict/setprintername, max 31 MacRoman bytes)"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "New AppleTalk NBP printer name (1–31 MacRoman bytes)")
            var newName: String

            func run() async throws {
                // Validate locally before opening AppleTalk transport.
                do {
                    _ = try LaserWriterPostScriptBuilder.validateNBPPrinterName(newName)
                } catch {
                    throw ValidationError(error.localizedDescription)
                }

                try await utility.withUtility { lw, oldName, _ in
                    try await lw.renamePrinter(to: newName, password: utility.password)
                    print("Renamed '\(oldName.sanitizedForDisplay())' to '\(newName.sanitizedForDisplay())'.")
                    print("Note: Some LaserWriter models require a brief pause or restart before advertising the new NBP name.")
                }
            }
        }

        // MARK: - aft print utility download-font

        struct DownloadFont: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "download-font",
                abstract: "Download a Type 1 (.pfa / .pfb) or Classic Mac LWFN font to printer RAM or attached printer disk"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "Path to .pfa, .pfb, Classic Mac LWFN resource fork, AppleDouble, or MacBinary font file")
            var path: String

            @Option(name: .long, help: "Target storage location: ram (default) or disk")
            var destination: String = "ram"

            func run() async throws {
                guard let dest = PostScriptFontDestination(rawValue: destination.lowercased()) else {
                    throw ValidationError("Unknown --destination '\(destination)'. Expected 'ram' or 'disk'.")
                }

                let fileURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                let font: ConvertedPostScriptFont
                do {
                    font = try PostScriptFontConverter.convertFile(at: fileURL)
                } catch {
                    throw ValidationError(error.localizedDescription)
                }

                try await utility.withUtility { lw, name, sls in
                    let fontLabel = font.fontName ?? fileURL.lastPathComponent
                    print("Downloading \(fontLabel.sanitizedForDisplay()) [\(font.sourceFormat.displayName), \(font.byteCount) bytes] to \(dest.displayName) on \(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket))...")
                    let result = try await lw.downloadFont(
                        font,
                        destination: dest,
                        password: utility.password,
                        progress: { sent, total in
                            let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                            print("  Sent \(sent)/\(total) bytes (\(pct)%)")
                        }
                    )
                    if !result.stdout.isEmpty {
                        print(result.stdout.sanitizedForDisplay())
                    }
                    print("Font download completed.")
                }
            }
        }

        // MARK: - aft print utility exec

        struct Exec: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "exec",
                abstract: "Execute a PostScript snippet over PAP or open an interactive PostScript console REPL"
            )

            @OptionGroup var utility: Utility

            @Argument(help: "PostScript snippet to execute (omit for interactive PostScript REPL)")
            var postscript: String?

            @Option(name: .long, help: "Read PostScript snippet from a local file")
            var file: String?

            func run() async throws {
                let oneShotScript: String?
                if let filePath = file, !filePath.isEmpty {
                    let url = URL(fileURLWithPath: (filePath as NSString).expandingTildeInPath)
                    oneShotScript = try String(contentsOf: url, encoding: .utf8)
                } else {
                    oneShotScript = postscript
                }

                try await utility.withUtility { lw, name, sls in
                    if let snippet = oneShotScript {
                        let result = try await lw.execute(snippet)
                        if !result.stdout.isEmpty {
                            print(result.stdout)
                        }
                        if !result.stderr.isEmpty {
                            FileHandle.standardError.write(Data((result.stderr + "\n").utf8))
                        }
                        if result.hasPostScriptError {
                            throw ExitCode(1)
                        }
                        return
                    }

                    // Interactive PostScript console REPL (reads stdin off cooperative pool via TerminalHelpers).
                    print("Connected to \(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket)) — PostScript Console over PAP.")
                    print("Type PostScript expressions (e.g. 'product ==', 'pagecount ==', 'vmstatus == == ==') or 'quit' to exit.")
                    while true {
                        print("PS> ", terminator: "")
                        fflush(nil)
                        guard let line = await TerminalHelpers.readLineAsync() else {
                            print("")
                            break
                        }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty { continue }
                        let lowered = trimmed.lowercased()
                        if lowered == "quit" || lowered == "exit" || lowered == ".quit" {
                            break
                        }
                        do {
                            let result = try await lw.execute(trimmed)
                            if !result.stdout.isEmpty {
                                print(result.stdout)
                            }
                            if !result.stderr.isEmpty {
                                FileHandle.standardError.write(Data((result.stderr + "\n").utf8))
                            }
                        } catch {
                            FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
                        }
                    }
                }
            }
        }
    }
}
