// DtdbCommand.swift
// ClassicShareCLI
//
// Query Desktop DB for icon info

import ArgumentParser
import Foundation
import Utilities

struct Dtdb: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dtdb", abstract: "Query Desktop DB for icon info")
    @Argument(help: "Creator code to look up (optional)") var creator: String?
    @Argument(help: "Type code to look up (optional)") var type: String?

    func run() async throws {
        let state = REPLCommands.state

        // Download Desktop DB
        print("Reading Desktop DB...")

        let tempPath = "/tmp/Desktop_DB_\(ProcessInfo.processInfo.processIdentifier)"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        try await downloadDesktopDB(state: state, tempPath: tempPath)

        guard let data = FileManager.default.contents(atPath: tempPath) else {
            print("Failed to read Desktop DB")
            return
        }

        guard let db = DesktopDB.parse(data) else {
            print("Failed to parse Desktop DB")
            return
        }

        print("Parsed \(db.count) icon records")
        print("")

        if let creatorStr = creator {
            // Filter by creator
            let creatorCode = Utilities.FourCharCode(creatorStr)
            let records = db.records(forCreator: creatorCode)

            if records.isEmpty {
                print("No records found for creator '\(creatorStr)'")
                return
            }

            if let typeStr = type {
                // Show specific creator/type
                let typeCode = Utilities.FourCharCode(typeStr)
                let filtered = records.filter { $0.fileType == typeCode }

                if filtered.isEmpty {
                    print("No records found for \(creatorStr)/\(typeStr)")
                    return
                }

                print("Icons for \(creatorStr)/\(typeStr):")
                for record in filtered.sorted(by: { $0.iconType.rawValue < $1.iconType.rawValue }) {
                    let typeName = record.iconType.resourceType
                    print("  \(typeName): offset=0x\(String(format: "%08x", record.dataOffset)), size=\(record.dataSize)")
                }
            } else {
                // Show all types for this creator
                var typesSeen: Set<String> = []
                var types: [(type: Utilities.FourCharCode, icons: [DesktopDB.IconType])] = []

                for record in records {
                    let key = record.fileType.stringValue
                    if !typesSeen.contains(key) {
                        typesSeen.insert(key)
                        let icons = records.filter { $0.fileType == record.fileType }.map { $0.iconType }
                        types.append((record.fileType, icons))
                    }
                }

                print("Types for creator '\(creatorStr)': \(types.count)")
                for (typeCode, icons) in types.sorted(by: { $0.type.stringValue < $1.type.stringValue }) {
                    let iconList = icons.map { $0.resourceType }.joined(separator: ", ")
                    print("  \(typeCode.stringValue): \(iconList)")
                }
            }
        } else {
            // Show summary - top creators by number of types
            var creatorCounts: [Utilities.FourCharCode: Set<String>] = [:]
            for creator in db.creators {
                let types = Set(db.records(forCreator: creator).map { $0.fileType.stringValue })
                creatorCounts[creator] = types
            }

            let sorted = creatorCounts.sorted { $0.value.count > $1.value.count }
            print("Top creators by type count:")
            for (creator, types) in sorted.prefix(20) {
                print("  \(creator.stringValue): \(types.count) types")
            }
            print("")
            print("Total creators: \(db.creators.count)")
        }
    }

    /// Download Desktop DB to a temp file
    private func downloadDesktopDB(state: CLIState, tempPath: String) async throws {
        let result = try await state.downloadFile("Desktop DB")
        let url = URL(fileURLWithPath: tempPath)
        try result.data.write(to: url)
    }
}
