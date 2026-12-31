// ResdumpCommand.swift
// AfterTalkCLI
//
// Dump resource fork contents for debugging

import ArgumentParser
import Foundation
import AFPSession
import Shared
import Utilities

struct Resdump: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resdump", abstract: "Dump resource fork contents")
    @Argument(help: "File path") var path: String
    @Argument(help: "Resource type filter (e.g., icl8)") var filterType: String?
    @Argument(help: "Resource ID filter") var filterID: Int16?

    func run() async throws {
        let state = REPLCommands.state
        let item = try await state.session.locate(AFPPath(path))
        let listing = try await ResourceForkInspector.listRemote(
            session: state.session,
            path: item.name,
            directoryID: item.directoryID,
            filterType: filterType
        )

        print("Resource Fork Header:")
        print("  Data offset:  \(listing.header.dataOffset)")
        print("  Map offset:   \(listing.header.mapOffset)")
        print("  Data length:  \(listing.header.dataLength)")
        print("  Map length:   \(listing.header.mapLength)")
        print("")

        var byType: [String: [ResourceEntrySummary]] = [:]
        for entry in listing.entries {
            byType[entry.type, default: []].append(entry)
        }
        let sortedTypes = byType.keys.sorted()

        print("Resources Found: \(listing.totalResources)")
        for typeStr in sortedTypes {
            guard let typeEntries = byType[typeStr] else { continue }
            print("")
            print("  \(typeStr) (\(typeEntries.count) resources):")

            for entry in typeEntries {
                print("    ID \(entry.id): offset=\(entry.dataOffset), length=\(entry.length)")

                let shouldDump = filterType != nil && (filterID == nil || entry.id == filterID)
                if shouldDump && entry.length > 0 {
                    let (_, resourceData) = try await ResourceForkInspector.readRemote(
                        session: state.session,
                        path: item.name,
                        directoryID: item.directoryID,
                        type: entry.type,
                        id: entry.id
                    )
                    print("      Hex dump (\(resourceData.count) bytes):")
                    hexDump(resourceData, indent: "      ")
                }
            }
        }
    }

    /// Print hex dump of data
    private func hexDump(_ data: Data, indent: String = "") {
        let bytesPerLine = 16
        for lineStart in stride(from: 0, to: data.count, by: bytesPerLine) {
            let lineEnd = min(lineStart + bytesPerLine, data.count)
            let lineData = data[lineStart..<lineEnd]

            // Offset
            var line = String(format: "%@%04x: ", indent, lineStart)

            // Hex bytes
            for (i, byte) in lineData.enumerated() {
                line += String(format: "%02x ", byte)
                if i == 7 { line += " " }  // Extra space in middle
            }

            // Padding for incomplete lines
            let missing = bytesPerLine - lineData.count
            for i in 0..<missing {
                line += "   "
                if lineData.count + i == 7 { line += " " }
            }

            // ASCII representation
            line += " |"
            for byte in lineData {
                if byte >= 0x20 && byte < 0x7F {
                    line += String(UnicodeScalar(byte))
                } else {
                    line += "."
                }
            }
            line += "|"

            print(line)
        }
    }
}
