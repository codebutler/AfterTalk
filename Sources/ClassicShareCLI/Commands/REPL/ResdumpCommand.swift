// ResdumpCommand.swift
// ClassicShareCLI
//
// Dump resource fork contents for debugging

import ArgumentParser
import Foundation
import Utilities

struct Resdump: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resdump", abstract: "Dump resource fork contents")
    @Argument(help: "File path") var path: String
    @Argument(help: "Resource type filter (e.g., icl8)") var filterType: String?
    @Argument(help: "Resource ID filter") var filterID: Int16?

    func run() async throws {
        let state = REPLCommands.state

        // Read header
        let headerData = try await state.readResourceForkRange(path, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            print("Failed to parse resource fork header")
            return
        }

        print("Resource Fork Header:")
        print("  Data offset:  \(header.dataOffset)")
        print("  Map offset:   \(header.mapOffset)")
        print("  Data length:  \(header.dataLength)")
        print("  Map length:   \(header.mapLength)")
        print("")

        // Read map
        let mapData = try await state.readResourceForkRange(
            path,
            offset: Int32(header.mapOffset),
            length: Int32(header.mapLength)
        )

        // Build type filter: nil means all types, otherwise filter to specific type
        let typeFilter: [Utilities.FourCharCode]?
        if let filterType = filterType {
            typeFilter = [Utilities.FourCharCode(filterType)]
        } else {
            typeFilter = nil  // Get ALL resource types
        }

        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: typeFilter,
            ids: nil  // Get ALL IDs (we filter below for hex dump)
        )

        // Group by type for display
        var byType: [String: [ResourceFork.ResourceLocation]] = [:]
        for loc in locations {
            let typeStr = loc.type.stringValue
            byType[typeStr, default: []].append(loc)
        }

        // Sort type names for consistent output
        let sortedTypes = byType.keys.sorted()

        print("Resources Found: \(locations.count)")
        for typeStr in sortedTypes {
            guard let typeLocations = byType[typeStr] else { continue }
            print("")
            print("  \(typeStr) (\(typeLocations.count) resources):")

            for loc in typeLocations {
                // Read length + data
                let rawData = try await state.readResourceForkRange(
                    path,
                    offset: Int32(loc.dataOffset),
                    length: min(1028, 4 + 1024)  // 4 byte length + up to 1024 bytes of data
                )
                let length = rawData.count >= 4 ? Int(rawData.readBigEndianUInt32(at: 0)) : 0
                print("    ID \(loc.id): offset=\(loc.dataOffset), length=\(length)")

                // Hex dump if specific type AND id are provided (or just type with no id)
                let shouldDump = filterType != nil && (filterID == nil || loc.id == filterID)
                if shouldDump && length > 0 {
                    // Read full resource data if larger than initial read
                    let fullRawData: Data
                    if length > 1024 {
                        fullRawData = try await state.readResourceForkRange(
                            path,
                            offset: Int32(loc.dataOffset),
                            length: Int32(4 + length)
                        )
                    } else {
                        fullRawData = rawData
                    }

                    if fullRawData.count >= 4 + length {
                        let resourceData = fullRawData.subdata(in: 4..<(4 + length))
                        print("      Hex dump (\(length) bytes):")
                        hexDump(resourceData, indent: "      ")
                    }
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
